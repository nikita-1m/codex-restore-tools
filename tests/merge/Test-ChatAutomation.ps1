$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\scripts\chats\Codex-ChatVersions.ps1"
$bot=@{type='agentMessage';text="<heartbeat><automation_id>$([guid]::NewGuid())</automation_id></heartbeat>"}
if (!(Test-HeartbeatTurn @{status='completed';items=@($bot)})) { throw 'Missing heartbeat' }
foreach ($extra in @{type='userMessage'},@{type='agentMessage';text='User-facing reply'}) {
    if (Test-HeartbeatTurn @{status='completed';items=@($bot,$extra)}) { throw 'Ignored non-automation content' }
}
$local=@{Turns=@('base','a');Messages=@(@{},@{Heartbeat=$true})}
$remote=@{Turns=@('base','b');Messages=@(@{},@{Heartbeat=$true})}
if (!(Test-HeartbeatDifference $local $remote)) { throw 'Redundant conflict' }
$remote.Messages[1].Heartbeat=$false
if (Test-HeartbeatDifference $local $remote) { throw 'Suppressed meaningful divergence' }
