# A window that changes colour 30 times a second, for `e2e-calls.sh`: a still
# screen gives the encoder nothing to send.
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = 'None'
$form.StartPosition = 'Manual'
$form.Location = New-Object System.Drawing.Point(0, 0)
$form.Size = New-Object System.Drawing.Size(320, 240)
$form.TopMost = $true
$form.ShowInTaskbar = $false
$script:step = 0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 33
$timer.Add_Tick({
    $script:step++
    $form.BackColor = [System.Drawing.Color]::FromArgb(
        ($script:step * 5) % 256, ($script:step * 3) % 256, $script:step % 256)
    $form.Refresh()
})
$timer.Start()
[System.Windows.Forms.Application]::Run($form)
