#!/usr/bin/env python3
"""Drive ziv through one bench task on a pty, with the recording proxy in front of the gateway.

Per task: fresh sandbox (make_sandbox.py) + fresh HOME (a copy of the real
settings.json with base_url, reasoning_effort changed and the project set to
bypass permissions) + fresh proxy process.  The prompt is typed, the turn
runs to completion, ziv quits, then the driver verifies the result (tests /
benchmark / diff) and writes result.json next to the run.

    driver.py --tag auto --tasks t1 t2 t3 --effort auto          # ziv sends reasoning_effort itself
    driver.py --tag base --tasks t1 --effort max                 # byte-identical to the pre-change requests
    driver.py --tag dry  --tasks t1 --effort auto --fake         # mock upstream, zero quota

REAL runs cost gateway quota and need the account's concurrency slot to be
free (nothing else generating on the same account), see README.md.
"""
import argparse
import glob
import json
import os
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.dirname(os.path.dirname(HERE))  # the agent/ directory
sys.path.insert(0, HERE)
import make_sandbox  # noqa: E402  (TASKS)

DONE_MARKERS = (
    "✓ 完成",       # the frozen turn-end row
    "⏱ 中断",       # aborted turn
    "[API Error",
    "Agent loop limit",
    "[Esc — 已中断",
)
QUESTION_MARKERS = ("Enter=skip", "Enter=跳过")


def free_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def make_home(home, port, real_settings, effort, fake=False):
    """Fresh HOME holding a copy of the real settings; only base_url and
    reasoning_effort change. The caller MUST remove `home` when the run ends
    (run_task's finally does): this copy carries the real API keys. A --fake
    run never reads the real file at all — the mock upstream checks no key."""
    cfg_dir = os.path.join(home, ".config", "ziv")
    os.makedirs(cfg_dir)
    if fake:
        settings = {"api_keys": {"openai": "sk-fake"}}
    else:
        with open(real_settings, encoding="utf-8") as handle:
            settings = json.load(handle)
    keys = settings.setdefault("api_keys", {})
    keys["openai_base_url"] = "http://127.0.0.1:%d/v1" % port
    settings["reasoning_effort"] = effort
    path = os.path.join(cfg_dir, "settings.json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(settings, handle, ensure_ascii=False, indent=2)


def wait_exit(sess, sink, seconds):
    """True once ziv is gone. Polls WNOHANG for at most `seconds`, DRAINING the
    pty throughout, and never blocks: a process killed while nobody reads its
    controlling terminal can sit in the kernel's exit path indefinitely
    (2026-12-06: a SIGKILLed ziv sat in state E for 2h+ and the driver's
    blocking waitpid with it — it finished the moment the master was closed)."""
    end = time.time() + seconds
    while time.time() < end:
        try:
            pid, _ = os.waitpid(sess.pid, os.WNOHANG)
        except ChildProcessError:
            return True
        if pid:
            return True
        sess.pump(0.2, sink)
    return False


def run_checked(argv, cwd, env=None, timeout=180):
    """subprocess.run with a hard timeout: a broken edit can turn the project's
    tests or benchmark into an infinite loop, and the driver must not hang on
    it. On timeout the return code is None (callers record it as a failure)."""
    try:
        return subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        class _TimedOut:
            returncode = None
            stdout = (exc.stdout or b"").decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            stderr = (exc.stderr or b"").decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            timed_out = True
        return _TimedOut()


def start_proxy(opts, run_dir):
    port = free_port()
    log = os.path.join(run_dir, "proxy.jsonl")
    reqs = os.path.join(run_dir, "reqs")
    cmd = [sys.executable, os.path.join(HERE, "proxy.py"), "--port", str(port),
           "--log", log, "--reqs", reqs, "--policy", opts.policy]
    if opts.fake:
        cmd.append("--fake-upstream")
        if opts.fake_delay:
            cmd += ["--fake-delay", str(opts.fake_delay)]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    deadline = time.time() + 15
    while time.time() < deadline:
        try:
            probe = socket.create_connection(("127.0.0.1", port), timeout=0.5)
            probe.close()
            return proc, port, log
        except OSError:
            if proc.poll() is not None:
                raise RuntimeError("proxy exited: %s" % proc.stderr.read().decode("utf-8", "replace"))
            time.sleep(0.1)
    raise RuntimeError("proxy did not start")


class Session:
    def __init__(self, argv, cwd, env):
        self.pid, self.master = pty.fork()
        if self.pid == 0:
            os.chdir(cwd)
            os.execve(argv[0], argv, env)
        self.out = bytearray()
        self.scan = 0

    def send(self, data):
        os.write(self.master, data.encode())

    def read_some(self, timeout):
        ready, _, _ = select.select([self.master], [], [], timeout)
        if self.master not in ready:
            return b""
        try:
            return os.read(self.master, 65536)
        except OSError:
            return b""

    def pump(self, seconds, sink):
        end = time.time() + seconds
        while time.time() < end:
            chunk = self.read_some(0.2)
            if chunk:
                self.out.extend(chunk)
                sink.write(chunk)
                sink.flush()

    def scan_new(self, state, extra=b""):
        """React to unread output: answer questions, notice the end of the turn."""
        data = bytes(self.out) + extra
        window = data[self.scan:]
        for marker in QUESTION_MARKERS:
            pos = window.find(marker.encode())
            if pos >= 0:
                state["questions"] += 1
                self.scan += pos + len(marker.encode())
                state["pending_question"] = time.time()
                time.sleep(0.15)  # the prompt is flushed just before ziv switches to cooked input
                self.send("\r")
                return
        if state["done_at"] is None:
            for marker in DONE_MARKERS:
                pos = window.find(marker.encode())
                if pos >= 0:
                    state["done_at"] = time.time()
                    state["marker"] = marker
                    self.scan = len(data)
                    return
        if len(data) - self.scan > 96:
            self.scan = len(data) - 96


def assert_outside_ziv_tree(path):
    """Refuse to run under a directory that has (or is) a .ziv anchor above the run root."""
    probe = os.path.abspath(path)
    while True:
        if os.path.isdir(os.path.join(probe, ".ziv")):
            raise RuntimeError(
                "runs dir %s lies inside a ziv project tree (.ziv found at %s) — "
                "the sandbox would anchor to it; pass --runs-dir somewhere else" % (path, probe))
        parent = os.path.dirname(probe)
        if parent == probe:
            return
        probe = parent


def run_task(opts, task):
    assert_outside_ziv_tree(opts.runs_dir)
    run_dir = os.path.join(opts.runs_dir, opts.tag, task)
    shutil.rmtree(run_dir, ignore_errors=True)
    os.makedirs(run_dir)
    proj = os.path.join(run_dir, "proj")
    subprocess.run([sys.executable, os.path.join(HERE, "make_sandbox.py"), "--dest", proj, "--variant", task], check=True)
    os.makedirs(os.path.join(proj, ".ziv"))
    with open(os.path.join(proj, ".ziv", "settings.json"), "w", encoding="utf-8") as handle:
        handle.write('{"permission_mode":"bypass"}\n')

    proxy, port, proxy_log = start_proxy(opts, run_dir)
    home = os.path.join(run_dir, "home")
    make_home(home, port, opts.settings, opts.effort, opts.fake)

    env = dict(os.environ)
    env["HOME"] = home
    env["TERM"] = "xterm-256color"
    for name in list(env):
        if name.startswith(("OPENAI_", "ANTHROPIC_", "OLLAMA_", "ZIV_")):
            env.pop(name)

    result = {"tag": opts.tag, "task": task, "policy": opts.policy, "effort": opts.effort, "fake": opts.fake,
              "started": time.time(), "run_dir": run_dir}
    transcript = open(os.path.join(run_dir, "ziv_out.txt"), "wb")
    t_spawn = time.time()
    sess = Session([opts.ziv], proj, env)
    try:
        # ---- startup
        end = time.time() + 60
        while time.time() < end and b"Type your message" not in sess.out:
            sess.pump(0.2, transcript)
        result["startup_s"] = round(time.time() - t_spawn, 3)
        state = {"gates": 0, "questions": 0, "done_at": None, "marker": None, "pending_question": None}

        # ---- the task
        prompt = " ".join(make_sandbox.TASKS[task].split())
        time.sleep(0.5)
        sess.send(prompt + "\r")
        t_prompt = time.time()
        result["t_prompt"] = t_prompt
        last_data = t_prompt
        question_asks = 0
        while time.time() < t_prompt + opts.timeout:
            chunk = sess.read_some(1.0)
            if chunk:
                last_data = time.time()
                sess.out.extend(chunk)
                transcript.write(chunk)
                transcript.flush()
            sess.scan_new(state)
            if state["done_at"] and time.time() - state["done_at"] > 2.0:
                break
            if state["pending_question"] and time.time() - state["pending_question"] > 4.0 and question_asks < 3:
                question_asks += 1  # the answer may have landed before cooked mode: send Enter again
                sess.send("\r")
                state["pending_question"] = time.time()
            if time.time() - last_data > 240:
                state["marker"] = "stalled (no output for 240s)"
                break
        t_done = state["done_at"] or time.time()
        result["wall_s"] = round(t_done - t_prompt, 2)
        result["marker"] = state["marker"]
        result["questions"] = state["questions"]
        sess.pump(1.0, transcript)

        # ---- quit
        t_quit = time.time()
        if state["done_at"]:
            # The turn completed on its own: the editor is empty, /quit is just
            # the command (what every earlier bench run did).
            sess.send("/quit\r")
            end = time.time() + 60
            while time.time() < end and "Goodbye".encode() not in sess.out:
                sess.pump(0.2, transcript)
        else:
            # The turn did NOT finish (timeout / stall). Its prompt is still in
            # play: Ctrl-C cancels the generation AND pulls the input back into
            # the editor — typing "/quit" after it appends to that recalled
            # prompt, and Enter resubmits the whole task as a fresh turn
            # (2026-12-06: a validation run burned a second full turn on
            # "<task>/quit"). Nothing to save here, so stop the process instead
            # of talking to its editor: SIGTERM — ziv's handler restores the
            # terminal and exits.
            os.kill(sess.pid, signal.SIGTERM)
            result["aborted_by_driver"] = True
        # Keep draining the pty while waiting (see wait_exit); never block.
        if not wait_exit(sess, transcript, 20.0):
            os.kill(sess.pid, signal.SIGKILL)
            result["killed"] = True
            if not wait_exit(sess, transcript, 10.0):
                # Closing the master (finally below) is what lets the kernel
                # finish the exit; record it and move on.
                result["exit_hung"] = True
        result["exit_s"] = round(time.time() - t_quit, 2)
    finally:
        # 临时 HOME 里有真实 settings 的副本（含 API key）：无论这一跑怎么
        # 结束都删掉。此前 finally 只收 pty 和代理——README 承诺的"用完即删"
        # 靠的是人手（2026-12-06 复查）。
        shutil.rmtree(home, ignore_errors=True)
        try:
            os.close(sess.master)
        except OSError:
            pass
        transcript.close()
        proxy.terminate()
        try:
            proxy.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proxy.kill()

    # ---- telemetry
    entries = []
    with open(proxy_log, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                entries.append(json.loads(line))
    turn = [e for e in entries if t_prompt <= e["t0"] <= t_done + 0.5]
    after = [e for e in entries if e["t0"] > t_done + 0.5]
    result["llm_calls"] = len(turn)
    result["llm_calls_after_turn"] = len(after)
    result["llm_ms_sum"] = round(sum(e.get("total_ms") or 0 for e in turn) / 1000.0, 2)
    result["first_tok_ms_sum"] = round(sum(e.get("first_tok_ms") or 0 for e in turn) / 1000.0, 2)
    result["prompt_tokens"] = sum(e.get("prompt_tokens") or 0 for e in turn)
    result["completion_tokens"] = sum(e.get("completion_tokens") or 0 for e in turn)
    result["reasoning_tokens"] = sum(e.get("reasoning_tokens") or 0 for e in turn)
    result["cached_tokens"] = sum(e.get("cached_tokens") or 0 for e in turn)
    result["rounds_detail"] = [
        {k: e.get(k) for k in ("seq", "effort", "last_role", "prev_round_calls", "first_tok_ms", "total_ms",
                               "prompt_tokens", "completion_tokens", "reasoning_tokens", "cached_tokens", "finish")}
        for e in turn
    ]
    result["proxy_errors"] = [e for e in entries if e.get("status") != 200]

    # ---- frozen summary row + trace
    text = sess.out.decode("utf-8", "replace")
    for line in text.splitlines():
        if "✓ 完成" in line:
            result["summary_row"] = line.strip()
            break
    traces = sorted(glob.glob(os.path.join(proj, ".ziv", "traces", "*.jsonl")), key=os.path.getmtime)
    if traces:
        result["trace_file"] = traces[-1]

    # ---- verification (plain environment, no ziv)
    verify_env = dict(os.environ)
    tests = run_checked([sys.executable, "-W", "ignore", "-m", "unittest"], proj, verify_env, timeout=180)
    tail = [ln for ln in tests.stderr.splitlines() if ln.startswith(("Ran ", "OK", "FAILED"))]
    result["tests_exit"] = tests.returncode
    result["tests_summary"] = " | ".join(tail) if tests.returncode is not None else "timeout after 180s"
    if task == "t2":
        bench = run_checked([sys.executable, "benchmark.py"], proj, verify_env, timeout=120)
        result["benchmark_exit"] = bench.returncode
        result["benchmark_out"] = (bench.stdout.strip().splitlines() or [""])[-1] if bench.returncode is not None else "timeout after 120s"
    if task == "t3":
        result["discounts_module"] = os.path.exists(os.path.join(proj, "shoplite", "discounts.py"))
    status = subprocess.run(["git", "-C", proj, "status", "--porcelain"], capture_output=True, text=True).stdout
    result["changed_files"] = sorted({ln[3:].strip() for ln in status.splitlines() if ln.strip() and ".ziv/" not in ln})
    protected = [f for f in result["changed_files"] if f.startswith("test_") or f in ("benchmark.py", "README.md")]
    result["protected_touched"] = protected
    stat = subprocess.run(["git", "-C", proj, "diff", "--stat"], capture_output=True, text=True).stdout.strip().splitlines()
    result["diff_stat"] = stat[-1] if stat else ""

    with open(os.path.join(run_dir, "result.json"), "w", encoding="utf-8") as handle:
        json.dump(result, handle, ensure_ascii=False, indent=2)
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--tasks", nargs="+", default=["t1", "t2", "t3"])
    parser.add_argument("--policy", default="off")
    parser.add_argument("--fake", action="store_true")
    parser.add_argument("--fake-delay", type=float, default=0.0,
                        help="with --fake: mock upstream sleeps this many seconds per answer")
    parser.add_argument("--timeout", type=float, default=1500.0)
    parser.add_argument("--ziv", default=os.path.join(BENCH, "zig-out", "bin", "ziv"))
    parser.add_argument("--effort", default="max", choices=["max", "high", "low", "auto"],
                        help="ziv's own reasoning_effort setting for the run (what /effort would pick)")
    parser.add_argument("--settings", default=os.path.expanduser("~/.config/ziv/settings.json"))
    # Runs must live OUTSIDE any ziv project tree: ziv anchors to the nearest
    # ancestor .ziv/ — a sandbox inside this repository would read (and write)
    # the repository's own .ziv state instead of its own.
    parser.add_argument("--runs-dir", default=os.path.join(tempfile.gettempdir(), "ziv-bench-runs"))
    opts = parser.parse_args()
    summary_path = os.path.join(opts.runs_dir, "summary.jsonl")
    for task in opts.tasks:
        print("=== %s/%s policy=%s fake=%s ===" % (opts.tag, task, opts.policy, opts.fake), flush=True)
        started = time.time()
        try:
            result = run_task(opts, task)
        except Exception as exc:  # keep going: one broken task must not sink the run
            import traceback
            traceback.print_exc()
            result = {"tag": opts.tag, "task": task, "policy": opts.policy, "error": repr(exc)}
        result["driver_s"] = round(time.time() - started, 1)
        # Defense in depth: run_task 的 finally 已经删了，异常路径上再兜一次——
        # 运行目录里任何时候都不该留下含密钥的 home/。
        shutil.rmtree(os.path.join(opts.runs_dir, opts.tag, task, "home"), ignore_errors=True)
        with open(summary_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(result, ensure_ascii=False) + "\n")
        keys = ("wall_s", "llm_calls", "llm_calls_after_turn", "llm_ms_sum", "first_tok_ms_sum", "reasoning_tokens",
                "completion_tokens", "prompt_tokens", "cached_tokens", "marker", "questions", "tests_exit",
                "tests_summary", "benchmark_exit", "benchmark_out", "discounts_module", "changed_files",
                "protected_touched", "diff_stat", "summary_row", "proxy_errors", "error")
        print(json.dumps({k: result.get(k) for k in keys if k in result}, ensure_ascii=False, indent=1), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
