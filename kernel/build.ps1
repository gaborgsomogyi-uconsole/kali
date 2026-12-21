# Build the uConsole kernel packages inside Docker Desktop on Windows.
# build.cmd runs this script without changing the PowerShell execution
# policy. See README.md.

$here = $PSScriptRoot
$imageTag = 'uconsole-kernel-builder'
$volume = 'uconsole-kernel-build'
$outDir = Join-Path $here 'out'

function Show-Usage {
	Write-Host @"
Usage: build.ps1 [--out DIR]
   or: build.cmd [--out DIR]

Builds the kernel pinned in source.env as Debian packages, in a Docker
container. The kernel source and build tree stay in the Docker volume
$volume; the packages, logs and build info go to the output folder,
default: $outDir

  --out, -o DIR   Output folder
  --help, -h      Show this help
"@
}

for ($i = 0; $i -lt $args.Count; $i++) {
	$arg = [string]$args[$i]
	if ($arg -ceq '--out' -or $arg -ceq '-o') {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a directory"
			exit 1
		}
		$i++
		$outDir = [string]$args[$i]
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

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
	Write-Error 'docker not found. Install Docker Desktop.'
	exit 1
}
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
	Write-Error "Docker isn't running ('docker info' failed). Start Docker Desktop and try again."
	exit 1
}

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$outDir = (Resolve-Path -LiteralPath $outDir).Path

Write-Host "== Building the $imageTag container image =="
& docker build -t $imageTag $here
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# The container has no git checkout, so the commit for the build info is
# read here. "-dirty" marks changed or untracked files under kernel/.
$buildCommit = ''
$debFullName = ''
$debEmail = ''
if (Get-Command git -ErrorAction SilentlyContinue) {
	$buildCommit = (& git -C $here rev-parse HEAD 2>$null | Out-String).Trim()
	if ($buildCommit -and (& git -C $here status --porcelain -- . | Out-String).Trim()) {
		$buildCommit = "$buildCommit-dirty"
	}
	# The packages' Maintainer field: this checkout's git identity.
	$debFullName = (& git -C $here config user.name 2>$null | Out-String).Trim()
	$debEmail = (& git -C $here config user.email 2>$null | Out-String).Trim()
}

$runArgs = @('run', '--rm', '--init')
if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
	$runArgs += '-it'
}
$runArgs += @(
	'-e', "BUILD_COMMIT=$buildCommit",
	'-e', "DEBFULLNAME=$debFullName",
	'-e', "DEBEMAIL=$debEmail",
	'-e', "JOBS=$env:JOBS",
	'-v', "${volume}:/build",
	'-v', "${here}:/src:ro",
	'-v', "${outDir}:/out",
	$imageTag
)

Write-Host "== Building the kernel (output folder $outDir is /out in the container) =="
& docker @runArgs
$rc = $LASTEXITCODE
Write-Host "Packages are in $outDir"
exit $rc
