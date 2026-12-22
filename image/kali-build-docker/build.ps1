# Build the uConsole CM4 Kali image inside Docker Desktop on Windows.
# build.cmd runs this script without changing the PowerShell execution
# policy. See README.md.
#
# Arguments are read from $args rather than a param() block, so options
# such as --with-4g reach kali-build-cm4.sh exactly as typed.

$here = $PSScriptRoot
$scriptsDir = Split-Path -Parent $here
$repoDir = Split-Path -Parent $scriptsDir
$imageTag = 'uconsole-kali-builder'
$buildVolume = 'uconsole-kali-build'
$workDir = Join-Path $scriptsDir 'kali-build-work'
$kernelRepo = Join-Path $repoDir 'apt'
$kernelDebs = ''
$supportDebs = ''
$buildArgs = @()

function Show-Usage {
	Write-Host @"
Usage: build.ps1 build [--with-4g] [--kernel-debs DIR [--support-debs DIR]] [--workdir DIR] [other options]
   or: build.cmd build [--with-4g] [--kernel-debs DIR [--support-debs DIR]] [--workdir DIR] [other options]

Runs kali-build-cm4.sh in a privileged Docker container. The downloaded
Kali image and the finished image go to the workdir on this machine,
default: $workDir
The working image is built in the Docker volume $buildVolume.
The uConsole kernel and the support packages come from their apt
repository, as $kernelRepo describes it, and the image keeps that
repository as an apt source. With --kernel-debs they come from folders on
this machine instead: the kernel packages from that folder, such as
kernel\out, where kernel\build.cmd puts them, and the support packages
from --support-debs, by default packages\out, where packages\build.cmd
puts them.

Options of kali-build-cm4.sh, all passed through:
  build               Required command.
  --with-4g, -4       Add support for the uConsole 4G extension.
  --kernel-debs, -k DIR  Folder with the uConsole kernel packages, instead of the apt repository.
  --support-debs, -p DIR Folder with the support packages, with --kernel-debs.
  --force, -f         Re-download the Kali image.
  --workdir, -w DIR   Where the download and the finished image go (a folder on this machine).
  --image-url, -u URL Kali RPi arm64 image URL (skips the checksum check).
  --extra-size, -s GB Build headroom added to the image (default 8).
"@
}

for ($i = 0; $i -lt $args.Count; $i++) {
	$arg = [string]$args[$i]
	if ($arg -ceq '--workdir' -or $arg -ceq '-w') {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a directory"
			exit 1
		}
		$i++
		$workDir = [string]$args[$i]
	}
	elseif ($arg -ceq '--kernel-debs' -or $arg -ceq '-k') {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a directory"
			exit 1
		}
		$i++
		$kernelDebs = [string]$args[$i]
	}
	elseif ($arg -ceq '--support-debs' -or $arg -ceq '-p') {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a directory"
			exit 1
		}
		$i++
		$supportDebs = [string]$args[$i]
	}
	elseif ($arg -ceq '--build-dir' -or $arg -ceq '-b') {
		Write-Error "$arg is chosen by this wrapper: the working image is built in the Docker volume $buildVolume."
		exit 1
	}
	elseif ($arg -ceq '--help' -or $arg -ceq '-h') {
		Show-Usage
		exit 0
	}
	else {
		$buildArgs += $arg
	}
}

if ($buildArgs.Count -eq 0) {
	Show-Usage
	exit 1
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

New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$workDir = (Resolve-Path -LiteralPath $workDir).Path
if ($kernelDebs -and -not (Test-Path -LiteralPath $kernelDebs -PathType Container)) {
	Write-Error "Kernel package folder not found: $kernelDebs. Build the kernel first (kernel\build.cmd)."
	exit 1
}
if ($supportDebs -and -not $kernelDebs) {
	Write-Error '--support-debs goes with --kernel-debs; otherwise the support packages come from the apt repository.'
	exit 1
}
if ($kernelDebs) {
	if (-not $supportDebs) {
		$supportDebs = Join-Path (Join-Path $repoDir 'packages') 'out'
	}
	if (-not (Test-Path -LiteralPath $supportDebs -PathType Container)) {
		Write-Error "Support package folder not found: $supportDebs. Build the support packages first (packages\build.cmd)."
		exit 1
	}
	$kernelDebs = (Resolve-Path -LiteralPath $kernelDebs).Path
	$supportDebs = (Resolve-Path -LiteralPath $supportDebs).Path
	$kernelArgs = @('-v', "${kernelDebs}:/kernel-debs:ro", '-v', "${supportDebs}:/support-debs:ro")
	$kernelScriptArgs = @('--kernel-debs', '/kernel-debs', '--support-debs', '/support-debs')
}
else {
	$kernelArgs = @('-v', "${kernelRepo}:/apt:ro")
	$kernelScriptArgs = @('--kernel-repo', '/apt')
}

Write-Host "== Building the $imageTag container image =="
& docker build -t $imageTag $here
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# The container has no git checkout, so the commit for the image's .info
# file is read here. "-dirty" marks uncommitted changes to tracked files.
$buildCommit = ''
if (Get-Command git -ErrorAction SilentlyContinue) {
	$buildCommit = (& git -C $scriptsDir rev-parse HEAD 2>$null | Out-String).Trim()
	if ($buildCommit -and (& git -C $scriptsDir status --porcelain --untracked-files=no | Out-String).Trim()) {
		$buildCommit = "$buildCommit-dirty"
	}
}

$runArgs = @('run', '--rm', '--init', '--privileged')
if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
	$runArgs += '-it'
}
# The working image is built in a Docker volume, a Linux filesystem inside
# Docker Desktop's VM: in a folder shared from Windows, resize2fs on a loop
# device corrupts the filesystem. The script then moves the finished image
# to the workdir.
$runArgs += @(
	'-e', "BUILD_COMMIT=$buildCommit",
	'-v', "${workDir}:/work",
	'-v', "${buildVolume}:/build",
	'-v', "$(Join-Path $scriptsDir 'kali-build-cm4.sh'):/src/kali-build-cm4.sh:ro"
)
$runArgs += $kernelArgs
$runArgs += @($imageTag, '--workdir', '/work', '--build-dir', '/build')
$runArgs += $kernelScriptArgs
$runArgs += $buildArgs

Write-Host "== Running the build (workdir $workDir is /work in the container) =="
& docker @runArgs
$rc = $LASTEXITCODE
Write-Host "Output files are in $workDir"
exit $rc
