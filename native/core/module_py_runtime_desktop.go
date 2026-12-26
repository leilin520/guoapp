//go:build darwin || linux || windows

package core

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// 桌面版 PY 运行时：系统 Python 3 子进程。
//
// 每个源（moduleID + 代码摘要）一个常驻子进程，Spider 实例在
// 进程内复用（init 状态、Session、缓存都保留）；请求经 stdin
// 按行 JSON 串行发送（Spider 非线程安全，同一源的调用排队）。
// 子进程无沙箱、继承当前用户权限——PY 源本质是代码，安装入口
// 必须提示只加可信来源（见 docs/py-source.md）。
//
// Python 查找顺序：环境变量 YINGGUO_PYTHON 指定路径优先；
// macOS 依次 Homebrew / python.org / 系统 python3（无 Xcode
// CLT 时 /usr/bin/python3 是会弹安装框的占位程序，须先确认
// xcode-select 可用才碰它）；Windows 依次 py 启动器、python、
// python3（Microsoft Store 占位程序靠 --version 探测排除）；
// Linux 用 PATH 里的 python3。要求 Python >= 3.8。

const (
	pyProcessMax      = 8
	pyProcessIdleTTL  = 10 * time.Minute
	pyCallTimeout     = 55 * time.Second
	pyResponseMaxLine = 32 << 20
)

type pyProcess struct {
	key      string
	cmd      *exec.Cmd
	stdin    io.WriteCloser
	stdout   *bufio.Reader
	stderr   *pyCappedBuffer
	tmpDir   string
	loaded   bool
	lastUsed time.Time
	mu       sync.Mutex
}

type pyCappedBuffer struct {
	mu   sync.Mutex
	data []byte
}

func (buffer *pyCappedBuffer) Write(p []byte) (int, error) {
	buffer.mu.Lock()
	defer buffer.mu.Unlock()
	buffer.data = append(buffer.data, p...)
	if len(buffer.data) > 64<<10 {
		buffer.data = buffer.data[len(buffer.data)-(64<<10):]
	}
	return len(p), nil
}

func (buffer *pyCappedBuffer) tail() string {
	buffer.mu.Lock()
	defer buffer.mu.Unlock()
	text := strings.TrimSpace(string(buffer.data))
	if len(text) > 1000 {
		text = text[len(text)-1000:]
	}
	return text
}

var pyProcesses = struct {
	sync.Mutex
	byKey map[string]*pyProcess
}{byKey: map[string]*pyProcess{}}

var pyPythonOnce sync.Once
var pyPythonPath string
var pyPythonErr error

func pyRuntimeCall(ctx context.Context, moduleID string, code []byte, request pyCallRequest) (json.RawMessage, error) {
	sum := sha256.Sum256(code)
	key := moduleID + "|" + hex.EncodeToString(sum[:8])
	process, err := pyAcquireProcess(key)
	if err != nil {
		return nil, err
	}
	result, err := process.call(ctx, code, request)
	if err != nil {
		// 超时/进程死亡/协议损坏时进程状态不可信，淘汰重建；
		// 源自身抛的异常在 call 内部已转成普通 error 且进程
		// 仍可用，不走这里（见 pySourceError）。
		var sourceErr *pySourceError
		if !errors.As(err, &sourceErr) {
			pyDropProcess(process)
		}
		return nil, err
	}
	return result, nil
}

// pySourceError 表示 Python 源自身抛出的异常，子进程仍健康。
type pySourceError struct{ message string }

func (err *pySourceError) Error() string { return err.message }

func pyAcquireProcess(key string) (*pyProcess, error) {
	pyProcesses.Lock()
	defer pyProcesses.Unlock()
	if process, ok := pyProcesses.byKey[key]; ok {
		process.lastUsed = time.Now()
		return process, nil
	}
	// 淘汰空闲过久或超上限的最旧进程。
	now := time.Now()
	for existingKey, process := range pyProcesses.byKey {
		if now.Sub(process.lastUsed) > pyProcessIdleTTL && process.tryKill() {
			delete(pyProcesses.byKey, existingKey)
		}
	}
	for len(pyProcesses.byKey) >= pyProcessMax {
		var oldestKey string
		var oldest time.Time
		for existingKey, process := range pyProcesses.byKey {
			if oldestKey == "" || process.lastUsed.Before(oldest) {
				oldestKey, oldest = existingKey, process.lastUsed
			}
		}
		if !pyProcesses.byKey[oldestKey].tryKill() {
			break // 最旧的正在执行调用，宁可暂时超上限也不杀
		}
		delete(pyProcesses.byKey, oldestKey)
	}
	process, err := pyStartProcess(key)
	if err != nil {
		return nil, err
	}
	pyProcesses.byKey[key] = process
	return process, nil
}

func pyDropProcess(process *pyProcess) {
	pyProcesses.Lock()
	if pyProcesses.byKey[process.key] == process {
		delete(pyProcesses.byKey, process.key)
	}
	pyProcesses.Unlock()
	process.kill()
}

// tryKill 仅在进程空闲（无进行中的调用）时杀掉它。
func (process *pyProcess) tryKill() bool {
	if !process.mu.TryLock() {
		return false
	}
	defer process.mu.Unlock()
	process.kill()
	return true
}

func (process *pyProcess) kill() {
	if process.cmd != nil && process.cmd.Process != nil {
		_ = process.cmd.Process.Kill()
		_, _ = process.cmd.Process.Wait()
	}
	if process.tmpDir != "" {
		_ = os.RemoveAll(process.tmpDir)
	}
}

func pyStartProcess(key string) (*pyProcess, error) {
	python, err := pyFindPython()
	if err != nil {
		return nil, err
	}
	tmpDir, err := os.MkdirTemp("", "yingguo-py-*")
	if err != nil {
		return nil, fmt.Errorf("PY 运行时启动失败：%w", err)
	}
	pythonArgs := []string{"-u", "-c", pyBootstrap}
	if runtime.GOOS == "windows" && strings.EqualFold(filepath.Base(python), "py.exe") {
		pythonArgs = append([]string{"-3"}, pythonArgs...)
	}
	cmd := exec.Command(python, pythonArgs...)
	cmd.Dir = tmpDir
	cmd.Env = pyProcessEnv()
	stderr := &pyCappedBuffer{}
	cmd.Stderr = stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		_ = os.RemoveAll(tmpDir)
		return nil, fmt.Errorf("PY 运行时启动失败：%w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = os.RemoveAll(tmpDir)
		return nil, fmt.Errorf("PY 运行时启动失败：%w", err)
	}
	if err := cmd.Start(); err != nil {
		_ = os.RemoveAll(tmpDir)
		return nil, fmt.Errorf("PY 运行时启动失败（%s）：%w", python, err)
	}
	return &pyProcess{
		key:      key,
		cmd:      cmd,
		stdin:    stdin,
		stdout:   bufio.NewReaderSize(stdout, 64<<10),
		stderr:   stderr,
		tmpDir:   tmpDir,
		lastUsed: time.Now(),
	}, nil
}

// pyProcessEnv 只透传子进程必需的环境变量，避免把宿主进程的
// 其它变量（可能含令牌）暴露给源代码。
func pyProcessEnv() []string {
	env := []string{"PYTHONDONTWRITEBYTECODE=1", "PYTHONIOENCODING=utf-8"}
	for _, name := range []string{
		"PATH", "HOME", "USERPROFILE", "TMPDIR", "TEMP", "TMP",
		"LANG", "LC_ALL", "SYSTEMROOT", "WINDIR",
	} {
		if value := os.Getenv(name); value != "" {
			env = append(env, name+"="+value)
		}
	}
	return env
}

func (process *pyProcess) call(ctx context.Context, code []byte, request pyCallRequest) (json.RawMessage, error) {
	process.mu.Lock()
	defer process.mu.Unlock()
	process.lastUsed = time.Now()

	payload := map[string]any{
		"extend": request.Extend,
		"method": request.Method,
		"args":   request.Args,
	}
	if !process.loaded {
		payload["code"] = request.Code
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	if _, err := process.stdin.Write(append(encoded, '\n')); err != nil {
		return nil, process.deadError("写入请求失败")
	}

	type outcome struct {
		line []byte
		err  error
	}
	done := make(chan outcome, 1)
	go func() {
		line, err := pyReadLine(process.stdout, pyResponseMaxLine)
		done <- outcome{line, err}
	}()
	timer := time.NewTimer(pyCallTimeout)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-timer.C:
		return nil, fmt.Errorf("PY 源执行超时（%s，%d 秒）", request.Method, int(pyCallTimeout.Seconds()))
	case result := <-done:
		if result.err != nil {
			return nil, process.deadError("读取响应失败")
		}
		var response struct {
			OK     bool            `json:"ok"`
			Result json.RawMessage `json:"result"`
			Error  string          `json:"error"`
		}
		if err := json.Unmarshal(result.line, &response); err != nil {
			return nil, process.deadError("响应不是有效 JSON")
		}
		process.loaded = true
		if !response.OK {
			return nil, &pySourceError{message: pyFriendlyError(request.Method, response.Error)}
		}
		if len(response.Result) == 0 {
			response.Result = json.RawMessage("{}")
		}
		return response.Result, nil
	}
}

func (process *pyProcess) deadError(what string) error {
	tail := process.stderr.tail()
	if tail != "" {
		return fmt.Errorf("PY 运行时进程异常退出（%s）：%s", what, tail)
	}
	return fmt.Errorf("PY 运行时进程异常退出（%s）", what)
}

// pyFriendlyError 把 Python traceback 收成一行可读错误，保留
// 最后一行异常信息；缺三方库时给出明确提示。
func pyFriendlyError(method, traceback string) string {
	lines := strings.Split(strings.TrimSpace(traceback), "\n")
	last := ""
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.TrimSpace(lines[i]) != "" {
			last = strings.TrimSpace(lines[i])
			break
		}
	}
	if strings.Contains(last, "ModuleNotFoundError") || strings.Contains(last, "ImportError") {
		return fmt.Sprintf("PY 源缺少 Python 三方库（%s）：%s。桌面版可先用 pip 安装该库，或换一个不依赖它的源", method, last)
	}
	if last == "" {
		last = "未知错误"
	}
	return fmt.Sprintf("PY 源执行失败（%s）：%s", method, last)
}

func pyReadLine(reader *bufio.Reader, limit int) ([]byte, error) {
	var line bytes.Buffer
	for {
		chunk, err := reader.ReadSlice('\n')
		line.Write(chunk)
		if line.Len() > limit {
			return nil, errors.New("响应过大")
		}
		switch err {
		case nil:
			return bytes.TrimSpace(line.Bytes()), nil
		case bufio.ErrBufferFull:
			continue
		default:
			if line.Len() > 0 && errors.Is(err, io.EOF) {
				return bytes.TrimSpace(line.Bytes()), nil
			}
			return nil, err
		}
	}
}

func pyFindPython() (string, error) {
	pyPythonOnce.Do(func() {
		pyPythonPath, pyPythonErr = pyProbePython()
	})
	return pyPythonPath, pyPythonErr
}

func pyProbePython() (string, error) {
	var candidates []string
	if override := strings.TrimSpace(os.Getenv("YINGGUO_PYTHON")); override != "" {
		candidates = append(candidates, override)
	}
	switch runtime.GOOS {
	case "darwin":
		candidates = append(candidates,
			"/opt/homebrew/bin/python3",
			"/usr/local/bin/python3",
		)
		// /usr/bin/python3 在未装 Xcode CLT 时是占位程序，
		// 运行会弹系统安装框；确认 CLT 存在后才用它。
		if exec.Command("xcode-select", "-p").Run() == nil {
			candidates = append(candidates, "/usr/bin/python3")
		}
	case "windows":
		candidates = append(candidates, "py", "python", "python3")
	default:
		candidates = append(candidates, "python3", "python")
	}
	for _, candidate := range candidates {
		path := candidate
		if !strings.ContainsRune(candidate, os.PathSeparator) {
			resolved, err := exec.LookPath(candidate)
			if err != nil {
				continue
			}
			path = resolved
		} else if _, err := os.Stat(candidate); err != nil {
			continue
		}
		if pyPythonVersionOK(path) {
			return path, nil
		}
	}
	return "", errors.New("PY 运行时未内置：桌面版需要系统 Python 3.8 或更新版本，未找到可用的 python3。安装 Python 3 后重启应用，或用环境变量 YINGGUO_PYTHON 指定解释器路径")
}

func pyPythonVersionOK(path string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	args := []string{"--version"}
	if runtime.GOOS == "windows" && strings.EqualFold(filepath.Base(path), "py.exe") {
		args = []string{"-3", "--version"}
	}
	output, err := exec.CommandContext(ctx, path, args...).CombinedOutput()
	if err != nil {
		return false
	}
	// "Python 3.12.4"
	fields := strings.Fields(strings.TrimSpace(string(output)))
	if len(fields) < 2 || fields[0] != "Python" {
		return false
	}
	parts := strings.Split(fields[1], ".")
	if len(parts) < 2 {
		return false
	}
	major, err1 := strconv.Atoi(parts[0])
	minor, err2 := strconv.Atoi(parts[1])
	return err1 == nil && err2 == nil && (major > 3 || (major == 3 && minor >= 8))
}
