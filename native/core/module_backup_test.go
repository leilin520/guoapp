package core

import (
	"context"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestModuleBackupExportAndRestore(t *testing.T) {
	example := filepath.Join("..", "module_example", "jsexample")
	manifest, err := os.ReadFile(filepath.Join(example, moduleManifest))
	if err != nil {
		t.Fatal(err)
	}
	code, err := os.ReadFile(filepath.Join(example, moduleEntry))
	if err != nil {
		t.Fatal(err)
	}
	engine := &nativeEngine{downloader: &Downloader{cfg: Config{dataDir: t.TempDir()}}, cacheDirectory: t.TempDir()}
	ctx := context.Background()
	t.Cleanup(func() { _, _ = engine.uninstallModule("jsexample") })

	// 空目录导出不报错。
	empty, err := engine.exportModulePackages()
	if err != nil || len(empty["items"].([]backupModulePackage)) != 0 {
		t.Fatalf("empty export = %v, %v", empty, err)
	}

	prepared, err := engine.prepareModule(ctx, testModulePackage(t, "", map[string]string{moduleManifest: string(manifest), moduleEntry: string(code)}), "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := engine.installModule(prepared.Token); err != nil {
		t.Fatal(err)
	}
	// 损坏的模块目录只进 skipped，不毁掉整份导出。
	broken := filepath.Join(engine.downloader.moduleRoot(), "brokenmod")
	if err := os.MkdirAll(broken, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(broken, moduleManifest), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}

	exported, err := engine.exportModulePackages()
	if err != nil {
		t.Fatal(err)
	}
	items := exported["items"].([]backupModulePackage)
	skipped := exported["skipped"].([]backupModuleSkipped)
	if len(items) != 1 || items[0].ID != "jsexample" || items[0].Package == "" {
		t.Fatalf("export items = %+v", items)
	}
	if len(skipped) != 1 || skipped[0].ID != "brokenmod" {
		t.Fatalf("export skipped = %+v", skipped)
	}

	// 卸载后用备份包恢复，模块重新注册且文件落盘。
	if _, err := engine.uninstallModule("jsexample"); err != nil {
		t.Fatal(err)
	}
	if nativeSourceAvailable("jsexample") {
		t.Fatal("uninstall left the module registered")
	}
	result, err := engine.installModulePackage(items[0].Package, "")
	if err != nil || result["source"] != "jsexample" || !nativeSourceAvailable("jsexample") {
		t.Fatalf("restore = %v, %v", result, err)
	}
	restored, err := os.ReadFile(filepath.Join(engine.downloader.moduleRoot(), "jsexample", moduleEntry))
	if err != nil || string(restored) != string(code) {
		t.Fatalf("restored entry mismatch: %v", err)
	}

	// 无效编码与非 zip 包被拒绝，不影响已装模块。
	if _, err := engine.installModulePackage("!!!not-base64!!!", ""); err == nil {
		t.Fatal("invalid base64 was accepted")
	}
	if _, err := engine.installModulePackage(base64.StdEncoding.EncodeToString([]byte("not a zip")), ""); err == nil || !strings.Contains(err.Error(), "zip") {
		t.Fatalf("non-zip package error = %v", err)
	}
	oversized := base64.StdEncoding.EncodeToString(make([]byte, modulePackageBytes+1))
	if _, err := engine.installModulePackage(oversized, ""); err == nil {
		t.Fatal("oversized package was accepted")
	}
	if !nativeSourceAvailable("jsexample") {
		t.Fatal("failed restores unregistered the module")
	}
}
