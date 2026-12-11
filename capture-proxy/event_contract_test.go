package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/url"
	"os"
	"sync"
	"testing"
)

func TestReporterWireContract(t *testing.T) {
	var b bytes.Buffer
	r := &reporter{enc: json.NewEncoder(&b)}
	p := &proxy{report: r}
	r.send(event{Type: "ready", Host: "127.0.0.1:41414"})
	target := &url.URL{Host: "fixture.invalid", Path: "/synthetic", RawQuery: "secret=fixture"}
	first, _ := p.beginRequest("GET", target)
	second, _ := p.beginRequest("POST", target)
	r.send(event{Type: "tls", Host: "fixture.invalid"})
	r.send(event{Type: "error", Message: "synthetic unscoped diagnostic"})
	r.send(event{Type: "request", RequestID: first, Status: 200, UploadBytes: 9})
	r.send(event{Type: "error", RequestID: second, Status: 502, UploadBytes: 3})
	r.send(event{Type: "tunnel", UploadBytes: 5})
	p.beginRequest("GET", target)
	if bytes.Contains(b.Bytes(), []byte("secret=fixture")) {
		t.Fatal("query in captured wire fixture")
	}
	expected := []int64{0, 1, 2, 2, 2, 2, 2, 2, 3}
	encoded := bytes.Split(bytes.TrimSpace(b.Bytes()), []byte("\n"))
	if len(encoded) != len(expected) {
		t.Fatalf("lines: %d", len(encoded))
	}
	for index, line := range encoded {
		var e event
		if err := json.Unmarshal(line, &e); err != nil || e.Sequence != uint64(index+1) || e.RequestsStarted != expected[index] {
			t.Fatalf("frame %d: %v", index, err)
		}
		if index == len(encoded)-1 && e.TotalUploadBytes != 17 {
			t.Fatalf("bad cumulative bytes %d", e.TotalUploadBytes)
		}
	}
	// Optional ephemeral exchange consumed by the Swift wire contract test.
	if path := os.Getenv("DEVRADAR_TEST_TRANSCRIPT"); path != "" {
		file, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = file.Write(b.Bytes()); err != nil {
			t.Fatal(err)
		}
		if err = file.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

type brokenEventOutput struct{ attempts int }

func (w *brokenEventOutput) Write(p []byte) (int, error) {
	w.attempts++
	return len(p) / 2, io.ErrShortWrite
}

func TestReporterBrokenAndConcurrentOutput(t *testing.T) {
	w := &brokenEventOutput{}
	notices := 0
	r := &reporter{enc: json.NewEncoder(w), onWriteError: func() { notices++ }}
	for i := 0; i < 3; i++ {
		if !errors.Is(r.send(event{Type: "tls"}), io.ErrShortWrite) {
			t.Fatal("lost broken-pipe result")
		}
	}
	if notices != 1 || w.attempts != 1 {
		t.Fatal("attempt to append to broken line")
	}
	var b bytes.Buffer
	r = &reporter{enc: json.NewEncoder(&b)}
	var wg sync.WaitGroup
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); r.send(event{Type: "tunnel", UploadBytes: 1}) }()
	}
	wg.Wait()
	d := json.NewDecoder(&b)
	for i := 1; i <= 32; i++ {
		var e event
		if err := d.Decode(&e); err != nil || e.Sequence != uint64(i) || e.TotalUploadBytes != int64(i) {
			t.Fatalf("non-serial metadata %d", i)
		}
	}
}

func TestReporterCounterLimits(t *testing.T) {
	// Every exact limit can be observed; exhaustion then fails atomically
	// even when the other two counters could still advance.
	for _, tc := range []struct {
		name            string
		sequence        uint64
		requests, bytes int64
		second          event
	}{
		{"sequence", math.MaxUint64 - 1, 3, 2, event{Type: "started", RequestID: "b", UploadBytes: 1}},
		{"requests", 5, math.MaxInt64 - 1, 2, event{Type: "started", RequestID: "b", UploadBytes: 1}},
		{"bytes", 5, 3, math.MaxInt64 - 2, event{Type: "started", RequestID: "b", UploadBytes: 3}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var dst bytes.Buffer
			stops := 0
			r := &reporter{enc: json.NewEncoder(&dst), sequence: tc.sequence, requestsStarted: tc.requests, totalUploadBytes: tc.bytes, onWriteError: func() { stops++ }}
			if err := r.send(event{Type: "started", RequestID: "a", UploadBytes: 2}); err != nil {
				t.Fatal(err)
			}
			previous := dst.String()
			var last event
			if err := json.Unmarshal(dst.Bytes(), &last); err != nil {
				t.Fatal(err)
			}
			if last.Sequence != tc.sequence+1 || last.RequestsStarted != tc.requests+1 || last.TotalUploadBytes != tc.bytes+2 {
				t.Fatalf("bad last valid snapshot: %+v", last)
			}
			for i := 0; i < 2; i++ {
				if err := r.send(tc.second); err == nil || err.Error() != "helper telemetry counter overflow" {
					t.Fatalf("expected explicit overflow, got %v", err)
				}
			}
			if dst.String() != previous || stops != 1 || r.sequence != last.Sequence || r.requestsStarted != last.RequestsStarted || r.totalUploadBytes != last.TotalUploadBytes {
				t.Fatal("overflow emitted or partially advanced a snapshot")
			}
		})
	}
}
