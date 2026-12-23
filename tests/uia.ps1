# 透過 Windows 的無障礙介面操作 OBS 的視窗。給 real_obs.py 和 tools/screenshots.py 用。
# 開 PowerShell 一次要兩秒，所以開著重複用：從標準輸入讀一行「視窗代碼<Tab>動作<Tab>名稱」，
# 印出結果，最後一行是「=== ok」或「=== failed」。
#   list            列出看得到的文字，欄位後面加上裡面填的內容
#   press <名稱>    按下名稱開頭是這段字的按鈕、選單或勾選框
#   where           列出每個東西的位置（給 tools/screenshots.py 畫框）
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes

# OBS 正在重畫視窗時會讀到一半失敗，等一下再讀
function Read-Window([long]$Hwnd) {
  for ($try = 1; ; $try++) {
    try {
      $window = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
      return @($window.FindAll('Subtree', [Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
        [pscustomobject]@{
          Element = $_; Name = $_.Current.Name.Replace("`n", ' / '); Rect = $_.Current.BoundingRectangle
          Type = $_.Current.ControlType.ProgrammaticName.Replace('ControlType.', '')
        }
      })
    } catch {
      if ($try -eq 10) { throw }
      Start-Sleep -Milliseconds 200
    }
  }
}

function Use-Window([long]$Hwnd, [string]$Action, [string]$Name) {
  $all = Read-Window $Hwnd
  if ($Action -eq 'list') {
    $value = [Windows.Automation.ValuePattern]::ValueProperty
    return $all | ForEach-Object { '{0}: {1}{2}' -f $_.Type, $_.Name, $(if ($_.Type -eq 'Edit') { ' = ' + $_.Element.GetCurrentPropertyValue($value) }) }
  }
  if ($Action -eq 'where') { return $all | ForEach-Object { '{0},{1},{2},{3}|{4}' -f $_.Rect.Left, $_.Rect.Top, $_.Rect.Right, $_.Rect.Bottom, $_.Name } }
  foreach ($e in $all | Where-Object { $_.Name.StartsWith($Name) }) {
    foreach ($kind in 'ExpandCollapse', 'Invoke', 'Toggle') {
      $pattern = $e.Element.GetSupportedPatterns() | Where-Object ProgrammaticName -eq "${kind}PatternIdentifiers.Pattern"
      if (-not $pattern) { continue }
      $p = $e.Element.GetCurrentPattern($pattern)
      switch ($kind) { Invoke { $p.Invoke() } ExpandCollapse { $p.Expand() } Toggle { $p.Toggle() } }
      return "$kind $($e.Name)"
    }
  }
  throw "找不到「$Name」。有：$($all.Name -join '｜')"
}

while ($null -ne ($line = [Console]::In.ReadLine())) {
  $hwnd, $action, $name = $line.Split("`t")
  try { Use-Window $hwnd $action $name; '=== ok' } catch { "$_"; '=== failed' }
}
