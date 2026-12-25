# Build the uConsole's support packages inside Docker Desktop on Windows.
# build.cmd runs this script without changing the PowerShell execution
# policy. See README.md.

$here = $PSScriptRoot
$imageTag = 'uconsole-packages-builder'
$outDir = Join-Path $here 'out'

function Show-Usage {
	Write-Host @"
Usage: build.ps1 [--out DIR]
   or: build.cmd [--out DIR]

Builds the uConsole's support packages for arm64 in a Docker container:
pinctrl, from the source pinned in pinctrl\source.env, brcmfmac-nexmon-dkms,
from the source pinned in brcmfmac-nexmon-dkms\source.env, and
uconsole-audio, uconsole-check, uconsole-defaults and uconsole-encrypt.
Then it tests uconsole-encrypt's encryption on loop devices, in a
privileged container.
The packages, logs and build info go to the output folder, default:
$outDir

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
& docker build --platform linux/arm64 -t $imageTag $here
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# The container has no git checkout, so the commit for the build info is
# read here. "-dirty" marks changed or untracked files under packages/.
$buildCommit = ''
if (Get-Command git -ErrorAction SilentlyContinue) {
	$buildCommit = (& git -C $here rev-parse HEAD 2>$null | Out-String).Trim()
	if ($buildCommit -and (& git -C $here status --porcelain -- . | Out-String).Trim()) {
		$buildCommit = "$buildCommit-dirty"
	}
}

$runArgs = @('run', '--rm', '--init', '--platform', 'linux/arm64')
if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
	$runArgs += '-it'
}
$runArgs += @(
	'-e', "BUILD_COMMIT=$buildCommit",
	'-v', "${here}:/src:ro",
	'-v', "${outDir}:/out",
	$imageTag
)

Write-Host "== Building the packages (output folder $outDir is /out in the container) =="
& docker @runArgs
$rc = $LASTEXITCODE
if ($rc -eq 0) {
	# The encryption needs loop devices and device-mapper, which only a
	# privileged container has.
	$testerTag = 'uconsole-encrypt-tester'
	Write-Host "== Testing uconsole-encrypt's encryption on loop devices, in a privileged container =="
	& docker build -t $testerTag (Join-Path $here 'uconsole-encrypt\tests')
	$rc = $LASTEXITCODE
	if ($rc -eq 0) {
		& docker run --rm --privileged -v "${here}:/src:ro" -v "${outDir}:/out" $testerTag
		$rc = $LASTEXITCODE
	}
}
Write-Host "Packages are in $outDir"
exit $rc
