$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\chats\Chat-Conflicts.ps1"
function Make-Version($text,$time) {
    @{Turns=@('first',$text);Messages=@(@{Text='private shared text';Time=1},@{Text=$text;Time=$time;Reply="Reply to $text"})}
}
$summary=New-ConflictSummary (Make-Version 'local change' 2) (Make-Version 'VM change' 3)
if ($summary.Common -ne 1 -or $summary.Sides[0].Messages.Count -ne 1 -or
    $summary.Sides[1].Messages[0] -ne 'VM change') { throw 'Wrong divergent preview' }
$screen = [Collections.Generic.List[string]]::new()
function Write-Host($Object,$ForegroundColor) { $screen.Add([string]$Object) }
function Read-Host { $answers.Dequeue() }
function Get-ReplacementPlan { if ($blocked) {throw 'Unsafe'}; @{Compatible=1;Incompatible=$archive;Incoming=0} }
function Make-Plan {
    $items = foreach ($key in 'one','two','three') {
        [pscustomobject]@{Id="copy-$key";OriginalId=$key;Name='Preview';Action='Separate';Conflict=$summary;Entries=@()}
    }
    return @{Changes=@($items)}
}
function Resolve-Choices($inputKeys) {
    $answers=[Collections.Generic.Queue[string]]::new()
    foreach ($key in $inputKeys) { $answers.Enqueue($key) }
    Resolve-MergeConflicts $case @{} @{} @{} @{} 'VM' 'unused'
}
$case=Make-Plan
if (!(Resolve-Choices @('D','l','A')) -or $case.Changes.Count -ne 2 -or
    $case.Changes[0].OriginalId -ne 'two') { throw 'Remaining shortcut changed a prior selection' }
foreach ($label in "LOCAL - $env:COMPUTERNAME", 'INCOMING - VM', 'L  Keep local', 'B  Use backup', 'D  Show details', 'D  Hide details', 'DETAILED VIEW', 'Assistant: Reply to VM change') {
    if (!($screen -clike "*$label*")) { throw "Missing conflict label $label" }
}
if ($screen -like '*private shared text*' -or @($screen -like '*Assistant:*').Count -ne 2) { throw 'Unexpected preview disclosure' }
$long=Make-Plan
$long.Changes[0].Conflict.Sides[0].Details[0].Reply='x'*600
$case=$long
$screen.Clear()
$null=Resolve-Choices @('D','Q')
if (!($screen -like '*Assistant: *...') -or ($screen -like ('*'+('x'*481)+'*'))) { throw 'Unbounded reply preview' }
$case=Make-Plan
if (Resolve-Choices @('K','Q')) { throw 'Cancel ignored' }
$case=Make-Plan
$archive=0
if (!(Resolve-Choices @('B','K','L')) -or $case.Changes[0].Action -ne 'Replace' -or
    $case.Changes[0].Id -ne 'one') { throw 'Backup choice failed' }
$case=Make-Plan
$archive=1
if (!(Resolve-Choices @('B','A')) -or $case.Changes[0].Action -ne 'ArchiveHost') { throw 'Lost dependent histories' }
$case=Make-Plan
$blocked=$true
if (!(Resolve-Choices @('B','L','A')) -or $case.Changes.Count -ne 2) { throw 'Allowed unsafe choice' }
