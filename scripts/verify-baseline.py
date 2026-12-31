"""在干净检出上核对依赖边界、固定快照与宿主资源。仅用 Python 标准库。"""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
CORE = "Packages/AgentAppCore"
TREE = "35b18f646c8bb4e3de1554e27ea18298e8dca35f"
FIXTURES = Path("Packages/T3ClientCore/Tests/T3ClientCoreTests/Fixtures")


def output(*args):
    return subprocess.check_output(args, cwd=ROOT).decode("utf-8").strip()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def check_sources():
    tree = output("git", "rev-parse", "HEAD:" + CORE)
    require(tree == TREE, f"AgentAppCore 树 ID 不符 {tree}")
    expected = output("git", "ls-tree", "-r", "HEAD", "--", CORE).splitlines()
    require(len(expected) == 26, "底座应有包清单和 25 个实现文件")
    for row in expected:
        metadata, path = row.split("\t", 1)
        mode, kind, oid = metadata.split()
        require(mode == "100644" and kind == "blob", f"底座文件模式不符 {path}")
        actual = output("git", "hash-object", "--no-filters", "--", path)
        require(actual == oid, f"底座字节变化 {path}")
    drift = output("git", "status", "--porcelain", "--untracked-files=all", "--", CORE)
    require(not drift, f"底座含本地差异 {drift}")
    print(f"AgentAppCore {tree} · 26 blobs · 100644")

    for entry in output("git", "ls-files", "--stage", "-z").rstrip("\0").split("\0"):
        info, relative = entry.split("\t", 1)
        path = ROOT / relative
        require(info.split()[0] in ("100644", "100755"), f"禁止链接和子模块 {relative}")
        require(path.resolve().is_relative_to(ROOT) and not path.is_symlink(), f"路径越界 {relative}")
        if relative == "project.yml" or relative.endswith(".swift"):
            text = path.read_text(encoding="utf-8")
            require(not re.search(r"HermesIOS|[A-Za-z]:[\\/]zhangwei|/Users/[^/]+/", text),
                    f"编译输入含外部源码路径 {relative}")

    for name in ["AgentAppCore", "T3ClientCore"]:
        folder = "Packages/" + name
        package = json.loads(output("swift", "package", "--package-path", folder, "dump-package"))
        require(package["name"] == name and package["dependencies"] == [], f"包身份或依赖变化 {name}")
        require(any(p["platformName"] == "ios" and p["version"] == "15.0" for p in package["platforms"]),
                f"包部署目标不符 {name}")
        require(any(p["name"] == name for p in package["products"]), f"缺少库产品 {name}")
        print(f"{folder} · iOS 15.0 · 无外部包依赖")


def check_fixtures():
    wire = sorted((ROOT / FIXTURES).glob("v2-*.json"))
    manifest = hashlib.sha256()
    for path in wire:
        manifest.update(path.name.encode("utf-8") + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    require(len(wire) == 23 and manifest.hexdigest() == "6b1bf4983a00af793b2afc0f8d5da73e779a412d40d7e78516f92328dcf9abc5",
            "固定 v2 样例清单或内容变化")
    hashes = {
        FIXTURES / "current-v2.json": "58cf63712732dbf46963354c68d04bbc8ca99312cd8eca805df780d625d3f305",
        Path("docs/licenses/T3Code-MIT.txt"): "935d8f2af0c703f9c39517ee57cc4930b19d02d533be930b63f0e82f93614b43",
    }
    for path, expected in hashes.items():
        require(hashlib.sha256((ROOT / path).read_bytes()).hexdigest() == expected, f"来源文件变化 {path}")
    plan = (ROOT / "docs/技术方案.md").read_text(encoding="utf-8")
    samples = [json.loads(value) for value in re.findall(r"```json\s+(.*?)```", plan, re.DOTALL)]
    for name in ["subscribe-thread.json", "dispatch-text.json"]:
        data = json.loads((ROOT / FIXTURES / name).read_bytes())
        require(data in samples, f"样例与技术方案不符 {name}")
    print("23 份固定 v2 文件、1 份隔离回包、2 份方案样例及上游许可已核对")


def check_resources():
    info = plistlib.loads((ROOT / "T3CodeGo/Info.plist").read_bytes())
    for key, value in {
        "CFBundleDisplayName": "T3CodeGo",
        "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleShortVersionString": "$(MARKETING_VERSION)",
        "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
        "MinimumOSVersion": "$(IPHONEOS_DEPLOYMENT_TARGET)",
    }.items():
        require(info.get(key) == value, f"Info.plist 取值异常 {key}")
    for key in ["NSCameraUsageDescription", "NSLocalNetworkUsageDescription",
                "NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"]:
        require("T3CodeGo" in info[key], f"缺少宿主用途说明 {key}")
    require(not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"), "存在全局 ATS 例外")
    directory = ROOT / "T3CodeGo/Resources/Assets.xcassets/AppIcon.appiconset"
    icons = json.loads((directory / "Contents.json").read_bytes())["images"]
    require({icon["idiom"] for icon in icons} == {"iphone", "ipad", "ios-marketing"}, "图标设备类型不全")
    for icon in icons:
        image = directory / icon["filename"]
        data = image.read_bytes()
        size = float(icon["size"].split("x")[0]) * int(icon["scale"][0])
        require(data.startswith(b"\x89PNG\r\n\x1a\n") and data[25] == 2, f"需要 RGB PNG {image}")
        require(struct.unpack(">II", data[16:24]) == (size, size), f"图标像素错误 {image}")
    print(f"Info.plist · {len(icons)} 个图标规格")


def check_generated_project():
    project = ROOT / "T3CodeGo.xcodeproj"
    pbx = (project / "project.pbxproj").read_text(encoding="utf-8")
    packages = re.findall(r'\brelativePath = "?([^";]+)"?;', pbx)
    require(sorted(packages) == [CORE, "Packages/T3ClientCore"], "生成工程的本地包路径异常")
    require("XCRemoteSwiftPackageReference" not in pbx and "HermesIOS" not in pbx,
            "工程中出现远程包或旧仓库引用")
    for path in re.findall(r'\bpath = "?([^";]+)"?;', pbx):
        require(not re.search(r"^(/|[A-Za-z]:|~)|(^|/)\.\.(/|$)|\\", path), f"工程文件路径越界 {path}")

    scheme = ET.parse(project / "xcshareddata/xcschemes/T3CodeGo.xcscheme")
    targets = {node.get("BlueprintName") for node in scheme.findall(
        "./BuildAction/BuildActionEntries/BuildActionEntry/BuildableReference"
    )}
    tests = {node.get("BlueprintName") for node in scheme.findall(
        "./TestAction/Testables/TestableReference[@skipped='NO']/BuildableReference"
    )}
    require(tests == {"T3CodeGoTests", "T3CodeGoUITests"} and targets == tests | {"T3CodeGo"},
            "共享 scheme 未完整包含宿主与两个测试目标")
    print("生成工程 · 两个仓库内相对包路径 · 共享 scheme 含三个目标和两套测试")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", action="store_true", help="同时核对 XcodeGen 生成的工程与共享 scheme")
    args = parser.parse_args()
    check_sources()
    check_fixtures()
    check_resources()
    if args.project:
        check_generated_project()
