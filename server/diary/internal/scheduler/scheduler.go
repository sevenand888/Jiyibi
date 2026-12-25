package scheduler

import (
	"context"
	"log/slog"
	"sync"
	"time"
)

// Group tracks scheduled workers so storage stays open until they have stopped.
type Group struct{ wg sync.WaitGroup }

func (g *Group) RunDaily(ctx context.Context, name string, loc *time.Location, hour, minute int, fn func(context.Context, time.Time)) {
	g.wg.Add(1)
	go func() { defer g.wg.Done(); RunDaily(ctx, name, loc, hour, minute, fn) }()
}

func (g *Group) RunWeekly(ctx context.Context, name string, loc *time.Location, weekday time.Weekday, hour, minute int, fn func(context.Context, time.Time)) {
	g.wg.Add(1)
	go func() { defer g.wg.Done(); RunWeekly(ctx, name, loc, weekday, hour, minute, fn) }()
}

func (g *Group) Wait(ctx context.Context) error {
	done := make(chan struct{})
	go func() { g.wg.Wait(); close(done) }()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// NextWeeklyRun returns the next occurrence of weekday at hour:minute in loc strictly after now.
func NextWeeklyRun(now time.Time, loc *time.Location, weekday time.Weekday, hour, minute int) time.Time {
	local := now.In(loc)
	candidate := time.Date(local.Year(), local.Month(), local.Day(), hour, minute, 0, 0, loc)
	deltaDays := (int(weekday) - int(local.Weekday()) + 7) % 7
	candidate = candidate.AddDate(0, 0, deltaDays)
	if !candidate.After(local) {
		candidate = candidate.AddDate(0, 0, 7)
	}
	return candidate
}

// NextDailyRun returns the next occurrence of hour:minute in loc strictly after now.
func NextDailyRun(now time.Time, loc *time.Location, hour, minute int) time.Time {
	local := now.In(loc)
	candidate := time.Date(local.Year(), local.Month(), local.Day(), hour, minute, 0, 0, loc)
	if !candidate.After(local) {
		candidate = candidate.AddDate(0, 0, 1)
	}
	return candidate
}

// RunWeekly blocks until ctx is cancelled, calling fn every week at the configured time.
func RunWeekly(ctx context.Context, name string, loc *time.Location, weekday time.Weekday, hour, minute int, fn func(context.Context, time.Time)) {
	for {
		next := NextWeeklyRun(time.Now(), loc, weekday, hour, minute)
		slog.Info("scheduler next run", "job", name, "next", next.Format(time.RFC3339))
		wait := time.Until(next)
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case fireAt := <-timer.C:
			if ctx.Err() != nil {
				return
			}
			fn(ctx, fireAt.In(loc))
		}
	}
}

// RunDaily blocks until ctx is cancelled, calling fn every day at the configured time.
func RunDaily(ctx context.Context, name string, loc *time.Location, hour, minute int, fn func(context.Context, time.Time)) {
	for {
		next := NextDailyRun(time.Now(), loc, hour, minute)
		slog.Info("scheduler next run", "job", name, "next", next.Format(time.RFC3339))
		wait := time.Until(next)
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case fireAt := <-timer.C:
			if ctx.Err() != nil {
				return
			}
			fn(ctx, fireAt.In(loc))
		}
	}
}
