#!/usr/bin/env python3
"""技能更新 / 完整性检查（mac-auto-update 的子步骤，跨平台）。

四类技能分别处理：

  builtin  Hermes 自带（随 Hermes 本体）  只看有没有新版本，不自动升级本体
  hub      skills.sh / GitHub / ClawHub   hermes skills check → 有更新才 update
  vendor   厂商 CLI 自带技能（如抖音）     <cli> self update
  local    ~/.hermes/skills               扫 SKILL.md 与基线比对，消失/读不到就报

只把「需要人看」的内容打到 stdout（调用方据此决定要不要通知）：
  ✅ hub 技能已更新
  ⚠️ Hermes 有新版本…
  ⚠️ 技能消失 / 读不到 / 扫描失败 / 更新失败

退出码恒为 0：失败也通过 stdout 上报，不打断整条更新流水线。
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

HOME = Path.home()
SKILLS_ROOT = Path(os.environ.get("SKILLS_ROOT", HOME / ".hermes" / "skills"))
BASELINE = Path(
    os.environ.get("SKILLS_BASELINE", HOME / ".config" / "mac-auto-update" / "skills-baseline.txt")
)
VENDOR_CLIS = ("douyin-open-cli",)
TIMEOUT = 300


def run(cmd: list[str], timeout: int = TIMEOUT) -> tuple[int, str]:
    """跑一条命令，返回 (returncode, 合并输出)。命令不存在时返回 (127, '')。"""
    if not shutil.which(cmd[0]):
        return 127, ""
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            encoding="utf-8",
            errors="replace",
        )
        return proc.returncode, (proc.stdout or "") + (proc.stderr or "")
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except Exception as exc:  # noqa: BLE001 - 任何异常都只上报，不抛出
        return 1, str(exc)


def check_builtin() -> list[str]:
    """Hermes 自带技能随本体走：只检查，不自动升级（升级本体要重启 gateway）。"""
    if not shutil.which("hermes"):
        return ["⚠️ 技能检查失败：找不到 hermes 命令"]
    rc, out = run(["hermes", "update", "--check"], timeout=180)
    if rc != 0:
        tail = out.strip().splitlines()[-1] if out.strip() else f"rc={rc}"
        return [f"⚠️ Hermes 版本检查失败：{tail}"]
    lowered = out.lower()
    if any(k in lowered for k in ("behind", "update available", "new commit", "可以更新")):
        last = out.strip().splitlines()[-1] if out.strip() else ""
        return [f"⚠️ Hermes 有新版本（自带技能随它更新，未自动升级）：{last}"]
    return []


def update_hub() -> list[str]:
    """hub 安装的技能：有更新才拉。"""
    if not shutil.which("hermes"):
        return []
    rc, out = run(["hermes", "skills", "check"], timeout=180)
    if rc == 127:
        return []
    if "no hub-installed" in out.lower():
        return []
    rc, out = run(["hermes", "skills", "update"], timeout=900)
    if rc != 0:
        tail = out.strip().splitlines()[-1] if out.strip() else f"rc={rc}"
        return [f"⚠️ hub 技能更新失败：{tail}"]
    return ["✅ hub 技能已更新"]


def update_vendor() -> list[str]:
    """厂商 CLI 自带的技能跟着它自己的升级器走。"""
    problems = []
    for cli in VENDOR_CLIS:
        if not shutil.which(cli):
            continue
        rc, out = run([cli, "self", "update"], timeout=600)
        if rc != 0:
            tail = out.strip().splitlines()[-1] if out.strip() else f"rc={rc}"
            problems.append(f"⚠️ 厂商技能更新失败（{cli}）：{tail}")
    return problems


def scan_skills() -> tuple[list[str], list[str], list[str]]:
    """返回 (全部技能相对路径, 不可读的, 无法扫描时的原因)。"""
    if not SKILLS_ROOT.is_dir():
        return [], [], [f"⚠️ 技能扫描失败：{SKILLS_ROOT} 不存在"]
    skills: list[str] = []
    unreadable: list[str] = []
    for path in SKILLS_ROOT.rglob("SKILL.md"):
        try:
            rel = path.relative_to(SKILLS_ROOT)
        except ValueError:
            continue
        depth = len(rel.parts) - 1
        if depth < 1 or depth > 3:
            continue
        name = str(rel.parent).replace(os.sep, "/")
        skills.append(name)
        if not os.access(path, os.R_OK):
            unreadable.append(name)
    if not skills:
        return [], [], [f"⚠️ 技能扫描失败：{SKILLS_ROOT} 下没有读到任何 SKILL.md"]
    return sorted(skills), sorted(unreadable), []


def check_local() -> list[str]:
    """本地技能没有上游，只能做完整性检查（消失 / 不可读）。"""
    current, unreadable, errors = scan_skills()
    if errors:
        return errors

    msgs = []
    if unreadable:
        msgs.append("⚠️ 技能读不到：" + " ".join(unreadable))

    if BASELINE.exists():
        previous = set(BASELINE.read_text(encoding="utf-8").split())
        now = set(current)
        missing = sorted(previous - now)
        added = sorted(now - previous)
        if added:
            print("新增技能：" + " ".join(added), file=sys.stderr)
        if missing:
            msgs.append("⚠️ 技能消失：" + " ".join(missing))

    BASELINE.parent.mkdir(parents=True, exist_ok=True)
    BASELINE.write_text("\n".join(current) + "\n", encoding="utf-8")
    return msgs


def main() -> int:
    messages: list[str] = []
    for step in (check_builtin, update_hub, update_vendor, check_local):
        try:
            messages.extend(step())
        except Exception as exc:  # noqa: BLE001 - 单步失败不影响其它步骤
            messages.append(f"⚠️ 技能检查异常（{step.__name__}）：{exc}")

    if messages:
        print("\n".join(messages))
    return 0


if __name__ == "__main__":
    sys.exit(main())