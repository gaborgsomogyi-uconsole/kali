# The uConsole apt repository's tool inside Docker Desktop on Windows: makes
# the signing key, makes and signs the repository, puts packages into its
# candidates' list and releases them, and tests it. repo.cmd runs this
# script without changing the PowerShell execution policy. See README.md.

$here = $PSScriptRoot
$repoDir = Split-Path -Parent $here
$imageTag = 'uconsole-apt-tool'
$buildVolume = 'uconsole-kali-build'
$outDir = Join-Path $here 'out'
$packagesDir = Join-Path (Join-Path $repoDir 'kernel') 'out'
$supportDir = Join-Path (Join-Path $repoDir 'packages') 'out'
$keyDir = Join-Path $env:USERPROFILE '.uconsole-apt-key'
$publicKey = Join-Path (Join-Path $here 'keyring') 'signing-key.asc'
$previousDir = ''
$siteDir = ''
$step = ''
$imageFile = ''
$published = $false

function Show-Usage {
	Write-Host @"
Usage: repo.cmd keygen [--key-dir DIR] [--out DIR]
       repo.cmd build [--packages DIR] [--support-packages DIR] [--key-dir DIR] [--out DIR]
       repo.cmd propose --previous DIR [--packages DIR] [--support-packages DIR] [--key-dir DIR] [--out DIR]
       repo.cmd release --previous DIR [--key-dir DIR] [--out DIR]
       repo.cmd withdraw --previous DIR [--key-dir DIR] [--out DIR]
       repo.cmd test [--packages DIR] [--support-packages DIR] [--previous DIR] [--out DIR]
       repo.cmd test --site DIR --step STEP [--previous DIR] [--packages DIR] [--support-packages DIR]
       repo.cmd upgrade-test --image FILE [--site DIR] [--published] [--out DIR]

  keygen        Makes the repository's signing key in the key folder and
                puts its public key into keyring\signing-key.asc. Asks for
                a passphrase. Run it once.
  build         Makes the first repository from the kernel packages and the
                support packages, into <out>\site, and signs it. Where a
                repository is published, a new package goes through
                propose and release.
  propose       Puts the packages that are not released into the
                candidates' list of the published repository, of which
                --previous names a copy, and signs that list. The
                repository goes to <out>\site.
  release       Releases the candidates of the published repository: its
                files move from the candidates' list to the released one.
                Signs both lists.
  withdraw      Empties the candidates' list of the published repository,
                and signs it.
  test          Runs keygen and the four commands above with a throwaway
                key and checks what they make, with apt among others; the
                repository it makes goes to <out>\test-site. With
                --previous, that repository has the published packages as
                its released ones and the packages given as candidates.
                With --site and --step, checks the repository that the
                step made against keyring\signing-key.asc, the packages
                given and the published repository.
  upgrade-test  Upgrades the kernel of a uConsole image from a repository,
                by default <out>\test-site, the way a uConsole does it,
                installs the support packages, and installs the
                repository's candidates and goes back from them. With
                --published, from the published repository, of which
                --site names the copy.

  build, propose, release and withdraw ask for the key's passphrase.

  --packages DIR  Kernel packages, default: $packagesDir
  --support-packages DIR
                  Support packages, default: $supportDir
  --key-dir DIR   Signing key folder, default: $keyDir
  --previous DIR  A copy of the published repository
  --site DIR      A repository that a command made
  --step STEP     The command that made it: build, propose, release or
                  withdraw
  --image FILE    A uConsole image (.img), as the image build makes it
  --out DIR       Output folder, default: $outDir
  --help, -h      Show this help
"@
}

if ($args.Count -lt 1) {
	Show-Usage
	exit 1
}
$command = [string]$args[0]
if ($command -ceq '--help' -or $command -ceq '-h') {
	Show-Usage
	exit 0
}
if (@('keygen', 'build', 'propose', 'release', 'withdraw', 'test', 'upgrade-test') -cnotcontains $command) {
	Write-Error "Unknown command: $command"
	Show-Usage
	exit 1
}
for ($i = 1; $i -lt $args.Count; $i++) {
	$arg = [string]$args[$i]
	if (@('--packages', '--support-packages', '--key-dir', '--previous', '--site', '--step', '--image', '--out') -ccontains $arg) {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a value"
			exit 1
		}
		$i++
		$value = [string]$args[$i]
		switch -CaseSensitive ($arg) {
			'--packages' { $packagesDir = $value }
			'--support-packages' { $supportDir = $value }
			'--key-dir' { $keyDir = $value }
			'--previous' { $previousDir = $value }
			'--site' { $siteDir = $value }
			'--step' { $step = $value }
			'--image' { $imageFile = $value }
			'--out' { $outDir = $value }
		}
	}
	elseif ($arg -ceq '--published') {
		$published = $true
	}
	elseif ($arg -ceq '--help' -or $arg -ceq '-h') {
		Show-Usage
		exit 0
	}
	else {
		Write-Error "Unknown argument: $arg"
		Show-Usage
		exit 1
	}
}

function Resolve-Folder([string]$path, [string]$what) {
	if (-not (Test-Path -LiteralPath $path -PathType Container)) {
		Write-Error "$what not found: $path"
		exit 1
	}
	return (Resolve-Path -LiteralPath $path).Path
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
	Write-Error 'docker not found. Install Docker Desktop.'
	exit 1
}
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
	Write-Error "Docker isn't running ('docker info' failed). Start Docker Desktop and try again."
	exit 1
}

# The commands that sign ask for the key's passphrase in a terminal.
$interactive = -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
if ((@('keygen', 'build', 'propose', 'release', 'withdraw') -ccontains $command) -and -not $interactive) {
	Write-Error "$command asks for the key's passphrase: run it in a terminal."
	exit 1
}

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$outDir = (Resolve-Path -LiteralPath $outDir).Path

Write-Host "== Building the $imageTag container image =="
& docker build -t $imageTag $here
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$runArgs = @('run', '--rm', '--init')
if ($interactive) {
	$runArgs += '-it'
}
$runArgs += @('-v', "${here}:/src:ro", '-v', "${outDir}:/out")
$toolArgs = @($command)
switch -CaseSensitive ($command) {
	'keygen' {
		if (Test-Path -LiteralPath $publicKey) {
			Write-Error "$publicKey exists already: the repository has its key."
			exit 1
		}
		New-Item -ItemType Directory -Force -Path $keyDir | Out-Null
		$keyDir = (Resolve-Path -LiteralPath $keyDir).Path
		$runArgs += @('-v', "${keyDir}:/key")
	}
	'build' {
		if ($previousDir) {
			Write-Error 'build makes the first repository. A package for a published repository goes through propose and release.'
			exit 1
		}
		$keyDir = Resolve-Folder $keyDir 'Key folder'
		$packagesDir = Resolve-Folder $packagesDir 'Kernel package folder'
		$supportDir = Resolve-Folder $supportDir 'Support package folder'
		$runArgs += @('-v', "${keyDir}:/key:ro", '-v', "${packagesDir}:/packages:ro", '-v', "${supportDir}:/support-packages:ro")
	}
	'propose' {
		if (-not $previousDir) {
			Write-Error 'propose needs --previous DIR, a copy of the published repository.'
			exit 1
		}
		$keyDir = Resolve-Folder $keyDir 'Key folder'
		$packagesDir = Resolve-Folder $packagesDir 'Kernel package folder'
		$supportDir = Resolve-Folder $supportDir 'Support package folder'
		$previousDir = Resolve-Folder $previousDir 'Published repository folder'
		$runArgs += @('-v', "${keyDir}:/key:ro", '-v', "${packagesDir}:/packages:ro", '-v', "${supportDir}:/support-packages:ro",
			'-v', "${previousDir}:/previous:ro")
	}
	{ $_ -ceq 'release' -or $_ -ceq 'withdraw' } {
		if (-not $previousDir) {
			Write-Error "$command needs --previous DIR, a copy of the published repository."
			exit 1
		}
		$keyDir = Resolve-Folder $keyDir 'Key folder'
		$previousDir = Resolve-Folder $previousDir 'Published repository folder'
		$runArgs += @('-v', "${keyDir}:/key:ro", '-v', "${previousDir}:/previous:ro")
	}
	'test' {
		$packagesDir = Resolve-Folder $packagesDir 'Kernel package folder'
		$supportDir = Resolve-Folder $supportDir 'Support package folder'
		$runArgs += @('-v', "${packagesDir}:/packages:ro", '-v', "${supportDir}:/support-packages:ro")
		if ($siteDir) {
			if (@('build', 'propose', 'release', 'withdraw') -cnotcontains $step) {
				Write-Error 'test --site needs --step STEP, the command that made the repository: build, propose, release or withdraw.'
				exit 1
			}
			$siteDir = Resolve-Folder $siteDir 'Repository folder'
			$runArgs += @('-v', "${siteDir}:/site:ro")
			$toolArgs += @('--site', $step)
		}
		elseif ($step) {
			Write-Error 'test takes --step only with --site.'
			exit 1
		}
		if ($previousDir) {
			$previousDir = Resolve-Folder $previousDir 'Published repository folder'
			$runArgs += @('-v', "${previousDir}:/previous:ro")
		}
	}
	'upgrade-test' {
		if (-not $imageFile -or -not (Test-Path -LiteralPath $imageFile -PathType Leaf)) {
			Write-Error 'upgrade-test needs --image FILE, a uConsole image.'
			exit 1
		}
		$imageFile = (Resolve-Path -LiteralPath $imageFile).Path
		if (-not $siteDir) {
			$siteDir = Join-Path $outDir 'test-site'
		}
		$siteDir = Resolve-Folder $siteDir 'Repository folder'
		# The image is attached through loop devices, and the changes go
		# into an overlay in the Docker volume of the image build.
		$runArgs += @('--privileged',
			'-v', "$(Split-Path -Parent $imageFile):/w:ro",
			'-v', "${siteDir}:/site:ro",
			'-v', "$(Join-Path (Join-Path $repoDir 'image') 'kali-build-cm4.sh'):/s/kali-build-cm4.sh:ro",
			'-v', "${buildVolume}:/build")
		$toolArgs += "/w/$(Split-Path -Leaf $imageFile)"
		if ($published) {
			$toolArgs += '--published'
		}
	}
}
$runArgs += $imageTag
$runArgs += $toolArgs

Write-Host "== $command =="
& docker @runArgs
$rc = $LASTEXITCODE
if ($command -ceq 'keygen' -and $rc -eq 0) {
	New-Item -ItemType Directory -Force -Path (Split-Path -Parent $publicKey) | Out-Null
	Copy-Item -LiteralPath (Join-Path $outDir 'signing-key.asc') -Destination $publicKey
	Write-Host "The public key is in $publicKey; the key folder is $keyDir"
}
exit $rc
