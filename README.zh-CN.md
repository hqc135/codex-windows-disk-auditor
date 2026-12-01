# Codex Windows 磁盘审计器

这是一个证据驱动的 Codex Skill，用于深度扫描 Windows 磁盘、比较月度增长、生成带风险分级的清理建议，并且只在用户明确批准后处理精确目标。

它不是“一键清垃圾”工具。

## 工作方式

1. 深度扫描文件系统，但不跟随目录联接、符号链接等 reparse point。
2. 将目录和大文件与 AppX、MSI、服务、计划任务及系统状态关联。
3. 区分已确认垃圾、可能可清理项、结构性系统占用和未知项。
4. 输出带编号、证据、影响和预计释放空间的候选清单。
5. 等待用户明确选择编号。
6. 使用清理清单进行 dry-run，并重新验证目标。
7. 只处理获批的精确路径，随后复查实际结果。

## 安装

```powershell
Copy-Item -Recurse `
  .\skills\audit-windows-disk `
  "$env:USERPROFILE\.codex\skills\audit-windows-disk"
```

如果 Codex 没有立即发现 Skill，请重启 Codex。

## 使用

```text
使用 $audit-windows-disk 深度扫描 C 盘，给出带编号的清理候选。
在我批准具体编号以前，不要删除任何内容。
```

也可以独立运行扫描脚本：

```powershell
.\skills\audit-windows-disk\scripts\Invoke-WindowsDiskAudit.ps1 `
  -Root C:\ `
  -OutputDirectory .\disk-audit-output `
  -HistoryDirectory .\disk-audit-history
```

季度加强扫描增加 `-Quarterly -MeasureAllocatedSize`。它只对大型、同尺寸的疑似重复文件计算哈希，不会读取所有文件内容。

## 安全边界

- 定期任务默认只生成报告。
- 普通扫描只读取元数据。季度查重会在本地读取候选文件的内容以计算哈希。
- 不遍历目录联接和符号链接。
- WinSxS、Installer、DriverStore、系统还原、页面文件和虚拟磁盘被归类为结构性占用，而不是垃圾。
- 清理需要当前清单、逐项批准、dry-run 和明确的执行口令。
- 执行器拒绝磁盘根目录、系统关键目录、通配符、已变化目标、reparse 路径、运行中的程序目录和系统维护期间的操作。
- 不包含遥测。

本地 JSON 中包含准确路径；公开分享报告前应检查其中是否包含用户名或应用名称。

## 测试

```powershell
.\tests\Test-SyntheticAudit.ps1
```

许可证：MIT
