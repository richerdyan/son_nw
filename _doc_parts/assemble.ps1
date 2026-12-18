#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$parts = 'D:\SON\SON_Work\d2drv1_eb\d2drv1_dengyiyun-eb\module\_doc_parts'
$order = @(
  '01_overview.md','05_common.md','06_dbg.md','07_memory.md','08_os.md',
  '09_l1c_phy.md','10_l1c_txrx.md','11_mac_tx.md','12_mac_rx.md',
  '13_nw_access.md','14_nw_sched.md','15_at.md','16_security_simu.md','18_appendix.md'
)
$nl = [string][char]13 + [string][char]10

$all = @()
foreach ($p in $order) {
  $all += (Get-Content -LiteralPath (Join-Path $parts $p) -Raw -Encoding UTF8)
}
$doc = ($all -join ($nl + $nl + '---' + $nl + $nl))

function Get-Anchor([string]$h) {
  $s = $h -replace '^#+\s*', ''
  $s = $s -replace '[`*_]', ''
  $s = $s.ToLower()
  $sb = New-Object System.Text.StringBuilder
  foreach ($ch in $s.ToCharArray()) {
    $code = [int][char]$ch
    $isCjk = (($code -ge 0x4E00) -and ($code -le 0x9FFF)) -or (($code -ge 0x3400) -and ($code -le 0x4DBF))
    if ($isCjk) { [void]$sb.Append($ch) }
    elseif (($code -ge 97 -and $code -le 122) -or ($code -ge 48 -and $code -le 57)) { [void]$sb.Append($ch) }
    elseif ($ch -eq ' ' -or $ch -eq '-' -or $ch -eq '_') { [void]$sb.Append('-') }
  }
  $r = $sb.ToString() -replace '-+', '-'
  return $r.Trim('-')
}

$m = [regex]::Matches($doc, '(?m)^##\s+.*$')
$toc = New-Object System.Text.StringBuilder
[void]$toc.Append('## 目录' + $nl + $nl)
foreach ($h in $m) {
  $t = ($h.Value -replace '^##\s+', '').Trim()
  $a = Get-Anchor $h.Value
  [void]$toc.Append('- [' + $t + '](#' + $a + ')' + $nl)
}
[void]$toc.Append($nl)

$mark = '## 1. 工程概览'
$idx = $doc.IndexOf($mark)
if ($idx -lt 0) { throw 'anchor not found' }
$final = $doc.Substring(0, $idx) + $toc.ToString() + $doc.Substring($idx)

$outdir = 'D:\SON\SON_Work\d2drv1_eb\d2drv1_dengyiyun-eb\module\docs'
New-Item -ItemType Directory -Path $outdir -Force | Out-Null
$out = Join-Path $outdir 'son_ps_module_guide.md'
$enc = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($out, $final, $enc)

Write-Output ('WROTE ' + $out)
Write-Output ('KB ' + [math]::Round((Get-Item $out).Length / 1KB, 1))
Write-Output ('LINES ' + ((Get-Content $out).Count))
Write-Output ('CHAPTERS ' + $m.Count)
