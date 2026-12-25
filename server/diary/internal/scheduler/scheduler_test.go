package scheduler

import (
	"context"
	"testing"
	"time"
)

func TestGroupStopsBeforeWaitReturns(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	var group Group
	group.RunDaily(ctx, "daily", time.UTC, 1, 0, func(context.Context, time.Time) { t.Error("cancelled schedule fired") })
	group.RunWeekly(ctx, "weekly", time.UTC, time.Monday, 1, 0, func(context.Context, time.Time) { t.Error("cancelled schedule fired") })
	cancel()
	waitCtx, stop := context.WithTimeout(context.Background(), time.Second)
	defer stop()
	if err := group.Wait(waitCtx); err != nil {
		t.Fatal(err)
	}
}

func shanghai() *time.Location {
	loc, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		return time.FixedZone("Asia/Shanghai", 8*3600)
	}
	return loc
}

func TestNextWeeklyRun(t *testing.T) {
	loc := shanghai()

	// Sunday 02:00 -> same day 03:00
	got := NextWeeklyRun(time.Date(2026, 12, 27, 2, 0, 0, 0, loc), loc, time.Sunday, 3, 0)
	want := time.Date(2026, 12, 27, 3, 0, 0, 0, loc)
	if !got.Equal(want) {
		t.Fatalf("before fire: got %v want %v", got, want)
	}

	// Sunday 03:00 -> next Sunday 03:00
	got = NextWeeklyRun(time.Date(2026, 12, 27, 3, 0, 0, 0, loc), loc, time.Sunday, 3, 0)
	want = time.Date(2027, 1, 3, 3, 0, 0, 0, loc)
	if !got.Equal(want) {
		t.Fatalf("exact fire: got %v want %v", got, want)
	}

	// Monday 12:00 -> upcoming Sunday 03:00
	got = NextWeeklyRun(time.Date(2026, 12, 21, 12, 0, 0, 0, loc), loc, time.Sunday, 3, 0)
	want = time.Date(2026, 12, 27, 3, 0, 0, 0, loc)
	if !got.Equal(want) {
		t.Fatalf("midweek: got %v want %v", got, want)
	}
}

func TestNextDailyRun(t *testing.T) {
	loc := shanghai()

	got := NextDailyRun(time.Date(2026, 12, 21, 3, 30, 0, 0, loc), loc, 4, 0)
	want := time.Date(2026, 12, 21, 4, 0, 0, 0, loc)
	if !got.Equal(want) {
		t.Fatalf("before daily: got %v want %v", got, want)
	}

	got = NextDailyRun(time.Date(2026, 12, 21, 4, 1, 0, 0, loc), loc, 4, 0)
	want = time.Date(2026, 12, 22, 4, 0, 0, 0, loc)
	if !got.Equal(want) {
		t.Fatalf("after daily: got %v want %v", got, want)
	}
}
