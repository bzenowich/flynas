// Exercise goroutines, timers, signals, GC, preemption (SIGURG), fork/exec, pipes.
package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"sync"
	"syscall"
	"time"
)

func spin(d time.Duration) int {
	n := 0
	for t := time.Now(); time.Since(t) < d; n++ {
	}
	return n
}

func main() {
	fail := 0
	check := func(name string, ok bool, detail string) {
		s := "PASS"
		if !ok {
			s = "FAIL"
			fail++
		}
		fmt.Printf("%s %s %s\n", s, name, detail)
	}

	// 1. goroutines + channels + GC
	var wg sync.WaitGroup
	sums := make([][32]byte, 64)
	for i := 0; i < 64; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			b := make([]byte, 1<<20)
			for j := range b {
				b[j] = byte(i + j)
			}
			sums[i] = sha256.Sum256(b)
			runtime.GC()
		}(i)
	}
	wg.Wait()
	check("goroutines+gc", sums[3] != sums[4], "")

	// 2. timers / sleep accuracy
	t0 := time.Now()
	time.Sleep(50 * time.Millisecond)
	el := time.Since(t0)
	check("sleep", el >= 50*time.Millisecond && el < 200*time.Millisecond, el.String())

	// 3. async preemption (needs SIGURG delivery + sigreturn with modified pc)
	runtime.GOMAXPROCS(1)
	done := make(chan bool)
	go func() { spin(300 * time.Millisecond); done <- true }()
	t0 = time.Now()
	time.Sleep(10 * time.Millisecond)
	el = time.Since(t0)
	<-done
	runtime.GOMAXPROCS(runtime.NumCPU())
	check("async-preempt", el < 150*time.Millisecond, el.String())

	// 4. signal handling via os/signal
	c := make(chan os.Signal, 1)
	signal.Notify(c, syscall.SIGUSR1)
	syscall.Kill(os.Getpid(), syscall.SIGUSR1)
	select {
	case s := <-c:
		check("signal", s == syscall.SIGUSR1, s.String())
	case <-time.After(2 * time.Second):
		check("signal", false, "timeout")
	}

	// 5. nil deref -> panic recovered (SIGSEGV -> sigpanic)
	func() {
		defer func() {
			r := recover()
			check("sigsegv-recover", r != nil, fmt.Sprint(r))
		}()
		var p *int
		*p = 1
	}()

	// 6. fork/exec + pipe
	out, err := exec.Command("/bin/echo", "child-ok").Output()
	check("exec", err == nil && string(out) == "child-ok\n", fmt.Sprintf("%q %v", out, err))

	// 7. file IO
	f, err := os.CreateTemp("", "gotest")
	if err == nil {
		f.WriteString("abc")
		f.Close()
		b, _ := os.ReadFile(f.Name())
		st, _ := os.Stat(f.Name())
		os.Remove(f.Name())
		check("file-io", string(b) == "abc" && st.Size() == 3, st.ModTime().String())
	} else {
		check("file-io", false, err.Error())
	}

	// 8. many threads (lwp_create) via blocking syscalls
	var wg2 sync.WaitGroup
	for i := 0; i < 32; i++ {
		wg2.Add(1)
		go func() {
			defer wg2.Done()
			runtime.LockOSThread()
			time.Sleep(20 * time.Millisecond)
		}()
	}
	wg2.Wait()
	check("threads", true, fmt.Sprint(runtime.NumGoroutine()))

	if fail > 0 {
		fmt.Println("FAILED", fail)
		os.Exit(1)
	}
	fmt.Println("ALL OK")
}
