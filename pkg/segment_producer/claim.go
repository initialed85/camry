package segment_producer

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"log"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

const (
	// djangolang namespaces advisory locks per table as (1337 + n, key). This is the segment
	// producer's own namespace, and these locks are session- rather than transaction-scoped: they
	// outlive every transaction and die with the connection that holds them.
	claimLockClassID = int32(1337 + 40)
)

// errClaimLost is terminal. A producer that cannot prove it owns its camera has to stop writing,
// because some live producer owns it and is writing the same files.
var errClaimLost = errors.New("lost the claim on this camera")

func claimLockKey(cameraID uuid.UUID) int32 {
	return int32(binary.BigEndian.Uint32(cameraID[:4]))
}

// claimFence is the proof that this process owns one camera: a session-scoped advisory lock held on
// a dedicated connection for as long as we write that camera's segments. A live producer's lock is
// visible to every other producer immediately, so a camera is never written by two of them at once,
// and if our connection dies the lock dies with it and the camera is free again.
//
// conn is nil whenever we have no session to prove anything with - before the first take, after a
// drop, and after release - so every probe reports that instead of touching a detached connection.
type claimFence struct {
	db       *pgxpool.Pool
	conn     *pgxpool.Conn
	cameraID uuid.UUID
	released bool
}

func newClaimFence(ctx context.Context, db *pgxpool.Pool, cameraID uuid.UUID) (*claimFence, error) {
	conn, err := db.Acquire(ctx)
	if err != nil {
		return nil, err
	}

	return &claimFence{db: db, conn: conn, cameraID: cameraID}, nil
}

func (f *claimFence) take(ctx context.Context) (bool, error) {
	if f.released {
		return false, fmt.Errorf("fence on camera %v is released", f.cameraID)
	}
	if f.conn == nil {
		return false, fmt.Errorf("no session to take the fence on camera %v with", f.cameraID)
	}

	var locked bool
	err := f.conn.
		QueryRow(ctx, "select pg_try_advisory_lock($1, $2)", claimLockClassID, claimLockKey(f.cameraID)).
		Scan(&locked)
	if err != nil {
		return false, err
	}

	return locked, nil
}

// owns reports whether this process is the one that took the fence. Taking is re-entrant for the
// owner, so we take and immediately release to keep the session's lock depth at one.
func (f *claimFence) owns(ctx context.Context) (bool, error) {
	locked, err := f.take(ctx)
	if err != nil || !locked {
		return false, err
	}

	var released bool
	err = f.conn.
		QueryRow(ctx, "select pg_advisory_unlock($1, $2)", claimLockClassID, claimLockKey(f.cameraID)).
		Scan(&released)
	if err != nil {
		return false, err
	}

	return true, nil
}

// drop detaches the current session's connection without giving it back to the pool. The session is
// gone - Postgres restarted, the backend was terminated, the socket died - and pgx only finds that
// out when a query fails on it, so returning the connection would hand the next Acquire a link that
// is already dead. Hijack panics on a connection that has already been detached, which is why
// f.conn is cleared here and nowhere else.
func (f *claimFence) drop(ctx context.Context) {
	if f.conn == nil {
		return
	}

	if dead := f.conn.Hijack(); dead != nil {
		closeCtx, closeCancel := context.WithTimeout(context.WithoutCancel(ctx), time.Second*2)
		_ = dead.Close(closeCtx)
		closeCancel()
	}

	f.conn = nil
}

// ensure holds the fence, and re-takes it when our session died. It is the only probe a producer
// should use while it is writing: a Postgres restart destroys every session-scoped lock at once
// without stopping any producer, and a producer that cannot prove it owns its camera has to stop
// writing that camera rather than share its file names with whoever re-claimed it.
//
// A probe that *errors* is different from a probe that says "not yours": the session is gone, so the
// lock went with it and the camera is free again. We take it back on a fresh connection unless
// another producer got there first, which means a Postgres restart costs a segment rather than the
// whole camera. That is the difference between this and the 2026-11-26 incident, where three
// producers lost their fences to an OOM-killed Postgres and spent 12 hours writing cameras that
// other producers had re-claimed, because nothing but a successful save ever asked.
func (f *claimFence) ensure(ctx context.Context) error {
	if f.released {
		return fmt.Errorf("no longer own the claim on camera %v: our fence is released: %w", f.cameraID, errClaimLost)
	}

	if f.conn != nil {
		owned, err := f.owns(ctx)
		if err == nil {
			if owned {
				return nil
			}

			return fmt.Errorf("no longer own the claim on camera %v: another producer holds it: %w", f.cameraID, errClaimLost)
		}

		log.Printf("warning: fence probe on camera %v failed (%v); re-establishing the session", f.cameraID, err)
		f.drop(ctx)
	}

	conn, err := f.db.Acquire(ctx)
	if err != nil {
		return fmt.Errorf("re-acquiring the fence connection on camera %v: %w", f.cameraID, err)
	}
	f.conn = conn

	locked, err := f.take(ctx)
	if err != nil {
		f.conn.Release()
		f.conn = nil

		return fmt.Errorf("re-taking the fence on camera %v: %w", f.cameraID, err)
	}
	if !locked {
		return fmt.Errorf("no longer own the claim on camera %v: claimed by another producer while our session was down: %w", f.cameraID, errClaimLost)
	}

	log.Printf("re-established the fence on camera %v", f.cameraID)

	return nil
}

func (f *claimFence) release(ctx context.Context) error {
	if f.released {
		return nil
	}
	f.released = true

	if f.conn == nil {
		return nil
	}

	var released bool
	err := f.conn.
		QueryRow(ctx, "select pg_advisory_unlock($1, $2)", claimLockClassID, claimLockKey(f.cameraID)).
		Scan(&released)
	if err != nil {
		// The session is broken, so the lock went with it; there is nothing to unlock and no
		// connection worth keeping.
		f.drop(ctx)

		return err
	}

	f.conn.Release()
	f.conn = nil

	return nil
}
