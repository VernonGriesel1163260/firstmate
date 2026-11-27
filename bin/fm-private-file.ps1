# Native private-record permissions for Git Bash/MSYS and Cygwin noacl mounts.
# Invoked by fm_pr_private_file_secure / fm_pr_private_mode_valid, not stat:
#   powershell.exe -NoProfile -NonInteractive -File <this> <secure|validate> <file>
# The protected DACL must contain exactly the current user, SYSTEM and local
# Administrators, plus the Codex sandbox identities when its local group exists.
# Sandbox identities retain Modify; only the first three receive FullControl.
# Both shell modes (600 records, 700 check scripts) use this DACL on Windows.
# SID comparison avoids localized account names. The sandbox SID is
# an explicitly trusted Codex identity, not a wildcard for arbitrary local users.
param(
    [Parameter(Mandatory=$true)][ValidateSet('secure','validate')][string]$Action,
    [Parameter(Mandatory=$true)][string]$Path
)
$ErrorActionPreference = 'Stop'
try {
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $trusted = @{}
    $trusted[$user.Value] = [System.Security.AccessControl.FileSystemRights]::FullControl
    $trusted['S-1-5-18'] = [System.Security.AccessControl.FileSystemRights]::FullControl
    $trusted['S-1-5-32-544'] = [System.Security.AccessControl.FileSystemRights]::FullControl
    try {
        $group = New-Object System.Security.Principal.NTAccount("$env:COMPUTERNAME\CodexSandboxUsers")
        $groupSid = $group.Translate([System.Security.Principal.SecurityIdentifier]).Value
        $trusted[$groupSid] = [System.Security.AccessControl.FileSystemRights]::Modify
        $trusted['S-1-5-21-3267122785-731961434-1240686942-2947225489'] = [System.Security.AccessControl.FileSystemRights]::Modify
    } catch [System.Security.Principal.IdentityNotMappedException] {
        # Codex is not installed on every Windows host.
    }
    $file = Get-Item -LiteralPath $Path -Force
    if ($file.PSIsContainer -or ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'private record must be a regular, non-reparse file'
    }
    if ($Action -eq 'secure') {
        # icacls updates only the DACL. Set-Acl/FileSecurity can attempt owner
        # or SACL writes and demand SeSecurityPrivilege even on owned files.
        # Grant trusted identities before removing inheritance so sandbox access
        # survives the transition. Never take ownership or request elevation.
        function Invoke-Icacls([string[]]$Arguments) {
            $output = & icacls.exe $Path @Arguments 2>&1
            if ($LASTEXITCODE -ne 0) { throw ($output -join "`n") }
        }
        foreach ($sid in $trusted.Keys) {
            if ($sid -eq 'S-1-5-21-3267122785-731961434-1240686942-2947225489') {
                # icacls cannot map this sandbox SID on some hosts. Read and
                # persist only Access (DACL), never Owner, Group or Audit.
                $access = [System.IO.File]::GetAccessControl($Path, [System.Security.AccessControl.AccessControlSections]::Access)
                $identity = New-Object System.Security.Principal.SecurityIdentifier($sid)
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($identity, $trusted[$sid], 'Allow')
                $access.SetAccessRule($rule)
                [System.IO.File]::SetAccessControl($Path, $access)
            } else {
                $rights = if ($trusted[$sid] -eq [System.Security.AccessControl.FileSystemRights]::FullControl) { 'F' } else { 'M' }
                Invoke-Icacls @('/grant:r', "*${sid}:$rights")
            }
        }
        Invoke-Icacls @('/inheritance:r')
        $existing = Get-Acl -LiteralPath $Path
        foreach ($rule in $existing.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier])) {
            $sid = $rule.IdentityReference.Value
            if ($rule.AccessControlType -eq 'Deny') {
                Invoke-Icacls @('/remove:d', "*$sid")
            } elseif (!$trusted.ContainsKey($sid)) {
                Invoke-Icacls @('/remove:g', "*$sid")
            }
        }
    }
    # Re-read even after setting: never report success based only on intent.
    $acl = Get-Acl -LiteralPath $Path
    if (!$acl.AreAccessRulesProtected) {
        throw 'private record has inherited permissions'
    }
    $seen = @{}
    foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        $sid = $rule.IdentityReference.Value
        if (!$trusted.ContainsKey($sid) -or $rule.AccessControlType -ne 'Allow' -or
            $rule.IsInherited -or $rule.InheritanceFlags -ne 'None' -or $rule.PropagationFlags -ne 'None' -or
            $rule.FileSystemRights -ne ($trusted[$sid] -bor [System.Security.AccessControl.FileSystemRights]::Synchronize) -or
            $seen.ContainsKey($sid)) {
            throw 'private record DACL differs from the trusted-principal policy'
        }
        $seen[$sid] = $true
    }
    if ($seen.Count -ne $trusted.Count) { throw 'private record is missing a trusted principal' }
    exit 0
} catch {
    [Console]::Error.WriteLine("private record ACL: " + $_.Exception.Message)
    exit 1
}
