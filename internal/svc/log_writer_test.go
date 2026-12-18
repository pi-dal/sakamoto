package svc

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestLogWriterChildHelper(t *testing.T) {
	if os.Getenv("SAKAMOTO_LOG_TEST_CHILD") != "1" {
		return
	}
	mode := os.Args[len(os.Args)-1]
	switch mode {
	case "partial":
		_, _ = os.Stdout.WriteString("chunk-a ")
		time.Sleep(15 * time.Millisecond)
		_, _ = os.Stdout.WriteString("chunk-b\n")
		_, _ = os.Stdout.WriteString("  indented  message\r")
		time.Sleep(15 * time.Millisecond)
		_, _ = os.Stdout.WriteString("\n")
		_, _ = os.Stdout.WriteString("\n\r\n   \n")
		_, _ = os.Stdout.WriteString("trailing-stdout-unterminated")
		_, _ = os.Stderr.WriteString("trailing-stderr-unterminated")
	case "concurrent":
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				_, _ = fmt.Fprintf(os.Stdout, "stdout-line-%d-part1 ", i)
				time.Sleep(time.Millisecond)
				_, _ = os.Stdout.WriteString("part2\n")
			}
		}()
		go func() {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				_, _ = fmt.Fprintf(os.Stderr, "stderr-line-%d-part1 ", i)
				time.Sleep(time.Millisecond)
				_, _ = os.Stderr.WriteString("part2\n")
			}
		}()
		wg.Wait()
	}
	os.Exit(0)
}

func TestSupervisorLogWriterLineBufferingAndFlush(t *testing.T) {
	s, _ := recoveryFixture(t)
	s.command = func(_, _, _ string) *exec.Cmd {
		cmd := exec.Command(os.Args[0], "-test.run=^TestLogWriterChildHelper$", "--", "partial")
		cmd.Env = append(os.Environ(), "SAKAMOTO_LOG_TEST_CHILD=1")
		return cmd
	}
	if reply := s.start(); !strings.HasPrefix(reply, "connected") {
		t.Fatalf("unexpected start reply: %s", reply)
	}
	waitRecovery(t, func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return !s.runningLocked()
	})
	logs := s.lastLogs(50)
	findIdx := func(suffix string) int {
		for i, entry := range logs {
			if strings.HasSuffix(entry, "] "+suffix) {
				return i
			}
		}
		return -1
	}
	if findIdx("chunk-a chunk-b") < 0 {
		t.Fatalf("partial chunks were not reassembled into one log line: %v", logs)
	}
	if findIdx("chunk-a") >= 0 || findIdx("chunk-b") >= 0 {
		t.Fatalf("partial chunk emitted split log entries: %v", logs)
	}
	if findIdx("  indented  message") < 0 {
		t.Fatalf("indentation or internal spacing was lost: %v", logs)
	}
	for _, entry := range logs {
		if _, msg, ok := strings.Cut(entry, "] "); ok && strings.TrimSpace(msg) == "" {
			t.Fatalf("empty/whitespace line was logged: %v", logs)
		}
	}
	exitIdx := -1
	for i, entry := range logs {
		if strings.Contains(entry, "] sing-box exited:") {
			exitIdx = i
			break
		}
	}
	if exitIdx < 0 {
		t.Fatalf("missing child exit log: %v", logs)
	}
	outIdx := findIdx("trailing-stdout-unterminated")
	errIdx := findIdx("trailing-stderr-unterminated")
	if outIdx < 0 || errIdx < 0 {
		t.Fatalf("trailing unterminated stdout/stderr lines lost on exit: %v", logs)
	}
	if outIdx > exitIdx || errIdx > exitIdx {
		t.Fatalf("trailing child lines were flushed after exit log (out=%d err=%d exit=%d): %v", outIdx, errIdx, exitIdx, logs)
	}
}

func TestSupervisorLogWriterConcurrentStdoutStderr(t *testing.T) {
	s, _ := recoveryFixture(t)
	s.command = func(_, _, _ string) *exec.Cmd {
		cmd := exec.Command(os.Args[0], "-test.run=^TestLogWriterChildHelper$", "--", "concurrent")
		cmd.Env = append(os.Environ(), "SAKAMOTO_LOG_TEST_CHILD=1")
		return cmd
	}
	if reply := s.start(); !strings.HasPrefix(reply, "connected") {
		t.Fatalf("unexpected start reply: %s", reply)
	}
	waitRecovery(t, func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return !s.runningLocked()
	})
	logs := s.lastLogs(100)
	stdoutSeen := map[int]bool{}
	stderrSeen := map[int]bool{}
	for _, entry := range logs {
		_, msg, ok := strings.Cut(entry, "] ")
		if !ok || strings.HasPrefix(msg, "sing-box exited:") {
			continue
		}
		var n int
		if _, err := fmt.Sscanf(msg, "stdout-line-%d-part1 part2", &n); err == nil && msg == fmt.Sprintf("stdout-line-%d-part1 part2", n) {
			stdoutSeen[n] = true
			continue
		}
		if _, err := fmt.Sscanf(msg, "stderr-line-%d-part1 part2", &n); err == nil && msg == fmt.Sprintf("stderr-line-%d-part1 part2", n) {
			stderrSeen[n] = true
			continue
		}
		t.Fatalf("split or interleaved log line observed: %q (all=%v)", msg, logs)
	}
	if len(stdoutSeen) != 20 || len(stderrSeen) != 20 {
		t.Fatalf("missing lines: stdout=%d stderr=%d logs=%v", len(stdoutSeen), len(stderrSeen), logs)
	}
}

func TestLogWriterDirectConcurrencyAndTrimming(t *testing.T) {
	s := &Server{}
	outW := newLogWriter(s)
	errW := newLogWriter(s)

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 25; i++ {
			_, _ = outW.Write([]byte("  alpha "))
			_, _ = outW.Write([]byte(fmt.Sprintf("%d\r\n\r\n   \n", i)))
		}
		_, _ = outW.Write([]byte("  final  tail\r"))
		outW.Flush()
		outW.Flush() // idempotent
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 25; i++ {
			_, _ = errW.Write([]byte("err-"))
			_, _ = errW.Write([]byte(fmt.Sprintf("%d\n", i)))
		}
		_, _ = errW.Write([]byte("err-tail"))
		errW.Flush()
	}()
	wg.Wait()

	logs := s.lastLogs(200)
	if len(logs) != 52 {
		t.Fatalf("expected 52 non-empty log lines (26 stdout + 26 stderr), got %d: %v", len(logs), logs)
	}
	foundTail := false
	for _, entry := range logs {
		if strings.HasSuffix(entry, "]   final  tail") {
			foundTail = true
		}
	}
	if !foundTail {
		t.Fatalf("indented unterminated tail with CR was not preserved: %v", logs)
	}
}
