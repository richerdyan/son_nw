$ErrorActionPreference = 'Stop'
$ws = 'D:\SON\SON_Work\d2drv1_eb\d2drv1_dengyiyun-eb\module'
$gbk = [System.Text.Encoding]::GetEncoding(936)
$srcC = $gbk.GetString([System.IO.File]::ReadAllBytes("$ws\l1c\src\l1c_txctrl.c"))
$srcH = $gbk.GetString([System.IO.File]::ReadAllBytes("$ws\l1c\inc\l1c_txctrl.h"))

# ---- tbsize_tbl : 27 x 110 ----
$s = $srcC.IndexOf('tbsize_tbl[TBS_TBALE_INDEX_LEN][MAX_RB_SIZE]')
$o = $srcC.IndexOf('{', $s); $e = $srcC.IndexOf('};', $o)
$tbs = [regex]::Matches($srcC.Substring($o, $e - $o), '\d+') | ForEach-Object { [int]$_.Value }
"tbsize_tbl values = $($tbs.Count) (expect 2970)"

# ---- tx_mod_tbs_index : N x 2 ----
$s2 = $srcH.IndexOf('tx_mod_tbs_index')
$o2 = $srcH.IndexOf('{', $s2); $e2 = $srcH.IndexOf('};', $o2)
$flat = [regex]::Matches($srcH.Substring($o2, $e2 - $o2), '\d+') | ForEach-Object { [int]$_.Value }
"tx_mod_tbs_index values = $($flat.Count) (rows $($flat.Count/2))"
$mod = @(); $itbs = @()
for ($i = 0; $i -lt [Math]::Floor($flat.Count / 2); $i++) { $mod += $flat[2 * $i]; $itbs += $flat[2 * $i + 1] }

$numRe = @(123, 135, 111, 123, 66, 78, 135, 147)   # numRePerRb[0][*], 1 TX antenna

function Get-Tbs([int]$prb, [int]$sfTypeIdx, [int]$mcs) {
    $maxRb = $prb
    if ($mcs -gt ($mod.Count - 1)) { $mcs = $mod.Count - 1 }
    $I = $itbs[$mcs]; $ModOrder = $mod[$mcs]; $ModOrderNew = $ModOrder
    $orig = [double]$tbs[($I * 110) + ($maxRb - 1)] * $numRe[$sfTypeIdx] * $prb
    $scale = [double]$numRe[7] * $ModOrder * $maxRb
    if ($scale -le 0) { return 0 }
    while ($mcs -gt 0) {
        if ($mcs -ge 17) { $ModOrderNew = 6 } elseif ($mcs -ge 10) { $ModOrderNew = 4 } else { $ModOrderNew = 2 }
        $res = $orig * $ModOrderNew / $scale
        $I = $itbs[$mcs]
        if ($tbs[($I * 110) + ($maxRb - 1)] -le [uint32]$res) { break }
        $mcs--
        $I = $itbs[$mcs]
    }
    return [math]::Floor($tbs[($I * 110) + ($maxRb - 1)] / 8)
}

$TYPE7 = 6; $TYPE2 = 1
foreach ($prb in 25, 50, 100) {
    "--- prb=$prb  (sf0 sfType7 + data sfType2 => 1 RU = 2 SF) ---"
    foreach ($m in 0, 4, 6, 9, 13, 15, 20, 26, 27) {
        $a = Get-Tbs $prb $TYPE7 $m
        $b = Get-Tbs $prb $TYPE2 $m
        "  mcs={0,-2} tb(sf7)={1,6} tb(sf2)={2,6}  => 1 RU = {3,6} bytes" -f $m, $a, $b, ($a + $b)
    }
}
