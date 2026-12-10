param([Parameter(Mandatory=$true)][string]$Directory, [switch]$CheckFile)
$ErrorActionPreference = 'Stop'
$path = [IO.Path]::GetFullPath($Directory)
$userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$trusted = @($userSid.Value, 'S-1-5-18', 'S-1-5-32-544')
if (-not $CheckFile -and -not [IO.Directory]::Exists($path)) {
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($userSid)
    $security.SetAccessRuleProtection($true, $false)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $userSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    [IO.Directory]::CreateDirectory($path, $security) | Out-Null
}
$item = Get-Item -LiteralPath $path -Force
if (($CheckFile -eq [bool]$item.PSIsContainer) -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'Choose a regular private ESPA state path on a local volume.'
}
$acl = $item.GetAccessControl()
$sidType = [Security.Principal.SecurityIdentifier]
if ($acl.GetOwner($sidType).Value -notin $trusted) { throw 'Unexpected ESPA directory owner.' }
foreach ($rule in $acl.GetAccessRules($true, $true, $sidType)) {
    if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted) {
        throw 'Choose a private ESPA state directory accessible only to the current user and system administrators.'
    }
}
