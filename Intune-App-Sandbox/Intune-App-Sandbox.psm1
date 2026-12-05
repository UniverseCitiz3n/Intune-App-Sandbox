function Copy-SandboxConfiguration {
	param(
		[Parameter(Mandatory)][string]$ConfigurationPath,
		[Parameter(Mandatory)][string]$Destination
	)

	# Filtering after enumeration keeps directories intact on Windows PowerShell 5.1.
	Get-ChildItem -LiteralPath $ConfigurationPath -ErrorAction Stop |
		Where-Object Name -ne 'IntuneWinAppUtil.exe' |
		Copy-Item -Destination $Destination -Recurse -Force -ErrorAction Stop
}

$Public = @(Get-ChildItem -Recurse -Path $PSScriptRoot\Public\*.ps1 | Where-Object { $_ -notmatch '\.Examples.ps1' })

foreach ($import in $Public) {
	try {
		. $import.fullname
	} catch {
		Write-Error -Message "Failed to import function $($import.fullname): $_"
	}
}

Export-ModuleMember -Function $Public.Basename