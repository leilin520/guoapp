package core

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func writeStorageFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
}

func seedDownloads(t *testing.T, root string) {
	t.Helper()
	writeStorageFile(t, filepath.Join(root, "index.json"), `{"records":[1]}`)
	writeStorageFile(t, filepath.Join(root, "source", "job", "media.mp4"), "video")
}

func pinDownloadLocation(t *testing.T, directory, target string) {
	t.Helper()
	data, _ := json.Marshal(map[string]string{"directory": target})
	writeStorageFile(t, filepath.Join(directory, "download-location.json"), string(data))
}

// iOS 专属目录：旧 Application Support/downloads 整体迁到 Documents/映果下载，
// 下载记录 index.json 随目录走；启动预建的空文件夹不挡迁移。
func TestDownloadLocationMigratesLegacyToDedicatedFolder(t *testing.T) {
	base := t.TempDir()
	directory := filepath.Join(base, "support")
	legacy := nativeDefaultDownloads(directory)
	fallback := filepath.Join(base, "Documents", "映果下载")
	seedDownloads(t, legacy)
	if err := os.MkdirAll(fallback, 0700); err != nil {
		t.Fatal(err)
	}

	if got := nativeDownloadLocation(directory, fallback, true); got != fallback {
		t.Fatalf("location = %s, want %s", got, fallback)
	}
	if body, err := os.ReadFile(filepath.Join(fallback, "source", "job", "media.mp4")); err != nil || string(body) != "video" {
		t.Fatalf("migrated media = %q, %v", body, err)
	}
	if _, err := os.Stat(filepath.Join(fallback, "index.json")); err != nil {
		t.Fatalf("migrated index missing: %v", err)
	}
	if _, err := os.Stat(legacy); !os.IsNotExist(err) {
		t.Fatalf("legacy should be gone: %v", err)
	}
	if _, err := os.Stat(filepath.Join(directory, "download-location.json")); !os.IsNotExist(err) {
		t.Fatalf("location pin should be removed: %v", err)
	}
}

// 旧版自动钉住旧目录时同样迁走；用户手动选过的其他目录不受影响。
func TestDownloadLocationMigrateRespectsManualChoice(t *testing.T) {
	base := t.TempDir()
	directory := filepath.Join(base, "support")
	legacy := nativeDefaultDownloads(directory)
	fallback := filepath.Join(base, "Documents", "映果下载")
	seedDownloads(t, legacy)
	pinDownloadLocation(t, directory, legacy)
	if got := nativeDownloadLocation(directory, fallback, true); got != fallback {
		t.Fatalf("pinned legacy location = %s, want %s", got, fallback)
	}

	base = t.TempDir()
	directory = filepath.Join(base, "support")
	legacy = nativeDefaultDownloads(directory)
	fallback = filepath.Join(base, "Documents", "映果下载")
	custom := filepath.Join(base, "support", "映果下载")
	seedDownloads(t, legacy)
	seedDownloads(t, custom)
	pinDownloadLocation(t, directory, custom)
	if got := nativeDownloadLocation(directory, fallback, true); got != custom {
		t.Fatalf("manual location = %s, want %s", got, custom)
	}
	if _, err := os.Stat(filepath.Join(legacy, "index.json")); err != nil {
		t.Fatalf("legacy must stay untouched: %v", err)
	}
}

// 新目录已有下载时以新目录为准，不翻回旧副本；全新安装直接用新目录。
func TestDownloadLocationMigratePrefersPopulatedFallback(t *testing.T) {
	base := t.TempDir()
	directory := filepath.Join(base, "support")
	legacy := nativeDefaultDownloads(directory)
	fallback := filepath.Join(base, "Documents", "映果下载")
	seedDownloads(t, legacy)
	seedDownloads(t, fallback)
	if got := nativeDownloadLocation(directory, fallback, true); got != fallback {
		t.Fatalf("location = %s, want %s", got, fallback)
	}
	if _, err := os.Stat(filepath.Join(legacy, "index.json")); err != nil {
		t.Fatalf("legacy leftover must stay: %v", err)
	}

	fresh := t.TempDir()
	freshFallback := filepath.Join(fresh, "Documents", "映果下载")
	if got := nativeDownloadLocation(filepath.Join(fresh, "support"), freshFallback, true); got != freshFallback {
		t.Fatalf("fresh location = %s, want %s", got, freshFallback)
	}
}

// 迁移失败（目标父路径不可用）时继续用旧目录、不钉死位置，下次启动重试。
func TestDownloadLocationMigrateFailureKeepsLegacy(t *testing.T) {
	base := t.TempDir()
	directory := filepath.Join(base, "support")
	legacy := nativeDefaultDownloads(directory)
	seedDownloads(t, legacy)
	documents := filepath.Join(base, "Documents")
	writeStorageFile(t, documents, "not a directory")
	fallback := filepath.Join(documents, "映果下载")

	if got := nativeDownloadLocation(directory, fallback, true); got != legacy {
		t.Fatalf("location = %s, want legacy %s", got, legacy)
	}
	if _, err := os.Stat(filepath.Join(legacy, "index.json")); err != nil {
		t.Fatalf("legacy records must stay: %v", err)
	}
	if _, err := os.Stat(filepath.Join(directory, "download-location.json")); !os.IsNotExist(err) {
		t.Fatalf("failure must not pin location: %v", err)
	}
}

// 非迁移平台（Android 外部默认目录）保持原语义：旧目录有下载且新目录为空时
// 钉住旧目录；新目录已有下载（恢复默认迁回后）则用新目录。
func TestDownloadLocationWithoutMigrateKeepsLegacyPin(t *testing.T) {
	base := t.TempDir()
	directory := filepath.Join(base, "support")
	legacy := nativeDefaultDownloads(directory)
	fallback := filepath.Join(base, "external", "downloads")
	seedDownloads(t, legacy)
	if got := nativeDownloadLocation(directory, fallback, false); got != legacy {
		t.Fatalf("location = %s, want legacy %s", got, legacy)
	}

	base = t.TempDir()
	directory = filepath.Join(base, "support")
	legacy = nativeDefaultDownloads(directory)
	fallback = filepath.Join(base, "external", "downloads")
	seedDownloads(t, legacy)
	seedDownloads(t, fallback)
	if got := nativeDownloadLocation(directory, fallback, false); got != fallback {
		t.Fatalf("location = %s, want %s", got, fallback)
	}
}
