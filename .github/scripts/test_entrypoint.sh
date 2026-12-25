#!/bin/sh

# shellcheck shell=busybox

# not enabling `errtrace` and `pipefail` since those are bash specific
set -o errexit # failing commands causes script to fail
set -o nounset # undefined variables causes script to fail

mkdir -p /var/lock/
mkdir -p /var/log/

CI_HELPERS="${CI_HELPERS:-/scripts/ci_helpers.sh}"
TEST_PACKAGES="binutils coreutils-timeout file"

source "$CI_HELPERS"

generic_tests_enabled() {
	[ "$ENABLE_GENERIC_TESTS" = 'true' ]
}

generic_tests_forced() {
	[ "$FORCE_GENERIC_TESTS" = 'true' ]
}

is_in_exec_path() {
	echo "$1" | grep -qE '^(/bin/|/sbin/|/usr/bin/|/usr/sbin/|/usr/libexec/)'
}

# Don't check deeply-nested libraries that might be there only for internal use
# Based on: strings /lib/ld-musl-*.so.1 | grep -E '(/lib|/usr/lib)'
is_in_lib_path() {
	echo "$1" | grep -qE '^(/lib|/usr/local/lib|/usr/lib)/[^/]+$'
}

is_apk() {
	[ "$PKG_MANAGER" = 'apk' ]
}

is_opkg() {
	[ "$PKG_MANAGER" = 'opkg' ]
}

check_hardcoded_paths() {
	local file="$1"

	if strings "$file" | grep -E '/build_dir/'; then
		status_warn "Binary $file contains a hardcoded build path"
		return 1
	fi

	status_pass "Binary $file does not contain any hardcoded build paths"
	return 0
}

# Libraries can be next to the programs in /usr/libexec. A static program has no
# interpreter, and not every other one is marked as position-independent.
is_program() {
	readelf -hl "$1" 2>/dev/null | grep -qE 'INTERP|EXEC|Position-Independent'
}

# Prints the signal if the command that wrote the log of time has crashed
get_crash_signal() {
	local signal
	signal=$(sed -n 's/^Command terminated by signal //p' "$1")
	[ -n "$signal" ] || return 0

	signal=$(kill -l "$signal")
	case "$signal" in
	ILL|TRAP|ABRT|BUS|FPE|SEGV|SYS) echo "SIG$signal" ;;
	esac
}

check_exec() {
	local file="$1"
	local skip_version_check="${2:-0}"

	if [ -x "$file" ]; then
		status_pass "File $file is executable"
	else
		status_fail "File $file is executable"
		return 1
	fi

	if [ "$skip_version_check" = 1 ]; then
		status_skip "Version check ($file)"
		return 0
	fi

	# Some executables behave differently depending on the filename, so if an
	# alternative link is present, try that first.
	# NB: Busybox doesn't support arrays
	local files_to_check=''
	local link_target
	while IFS= read -r -d '' link; do
		link_target=$(readlink -f "$link")
		if [ "$link_target" = "$file" ]; then
			files_to_check="$files_to_check $link"
		fi
	done < <(find /usr/bin -type l -print0 2>/dev/null)

	# Check the actual file last
	files_to_check="$files_to_check $file"

	local output signal
	local log=/tmp/check_exec.log
	local started=0
	for check_file in $files_to_check; do
		for flag in --version -version version -v -V --help -help -?; do
			# The exit status does not tell if a program crashed, because some
			# exit with 128 or more. Without the path, time would use the
			# timeout applet of BusyBox.
			output=$(time -o "$log" /usr/bin/timeout --kill-after=5s 10s "$check_file" "$flag" 2>&1) || true
			signal=$(get_crash_signal "$log")

			if echo "$output" | grep -F "$PKG_VERSION"; then
				[ -z "$signal" ] || status_warn "File $check_file prints its version and crashes with $signal"
				status_pass "Version check ($check_file)"
				return 0
			fi

			[ -n "$signal" ] || started=1
		done
	done

	# Some programs only crash on a flag that they don't know, so this needs a
	# crash with every flag
	if [ "$started" = 0 ] && is_program "$file"; then
		status_fail "File $file crashes at start with $signal"
		return 1
	fi

	status_warn "Version check ($file)"

	# Show part of last command's output to help with debugging
	if [ -z "$output" ]; then
		warn 'No output to show'
	else
		warn 'First 10 lines of the last output:'
		echo "$output" | head -n 10 | sed 's/^/  /'
	fi

	return 2
}

check_linked_libs() {
	local file="$1"
	local missing_libs
	missing_libs=$(ldd "$file" 2>/dev/null | grep "not found" || true)
	if [ -n "$missing_libs" ]; then
		status_fail "File $file has missing libraries:"
		echo "$missing_libs"
		return 1
	fi

	status_pass "All linked libraries for $file are present"
	return 0
}

# musl makes the code of a library writable for text relocations, but not the
# code of a program. Such a program crashes before main().
check_text_relocations() {
	local file="$1"

	if ! readelf -d "$file" 2>/dev/null | grep -q 'TEXTREL'; then
		status_pass "Binary $file does not contain text relocations"
		return 0
	fi

	if is_program "$file"; then
		status_fail "Program $file contains text relocations, so it can't start"
		return 1
	fi

	status_warn "Library $file contains text relocations"
	return 0
}

check_lib()	{
	local file="$1"

	local soname
	soname=$(readelf -d "$file" 2>/dev/null | grep 'SONAME' | sed -E 's/.*\[(.*)\].*/\1/')
	if [ -n "$soname" ]; then
		if [ "$(basename "$file")" = "$soname" ]; then
			status_warn "Library $file has the same name as its SONAME '$soname'. The library file should have a more specific version."
		else
			status_pass "Library $file has SONAME '$soname'"
		fi

		# When a library has a SONAME, there should be a symlink with the SONAME
		# pointing to the library file. This is usually in the same directory.
		local lib_dir
		lib_dir=$(dirname "$file")
		if [ "$(basename "$file")" != "$soname" ] && [ ! -L "$lib_dir/$soname" ]; then
			status_fail "Library $file has SONAME '$soname' but no corresponding symlink was found in $lib_dir"
			return 1
		elif [ "$(readlink -f "$lib_dir/$soname")" != "$(readlink -f "$file")" ]; then
			status_fail "Symlink for SONAME '$soname' does not point to $file"
			return 1
		else
			status_pass "SONAME link for $file is correct"
		fi
	else
		status_warn "Library $file doesn't have a SONAME"
	fi

	return 0
}

do_generic_tests() {
	local test_version_script="$1"

	local all_files
	if is_opkg; then
		all_files=$(opkg files "$PKG_NAME")
	elif is_apk; then
		all_files=$(apk info --contents "$PKG_NAME" | sed 's#^#/#')
	fi

	local files
	files=$(echo "$all_files" | grep -E '^(/bin/|/sbin/|/usr/bin/|/usr/libexec/|/usr/sbin/|/lib/|/usr/lib/)')

	local has_failure=0
	local exec_checked=0
	local version_missing=0
	for file in $files; do
		if [ ! -e "$file" ]; then
			# opkg files can list directories
			continue
		fi

		# Check if it is a symlink and if the target exists
		if [ -L "$file" ]; then
			if [ -e "$(readlink -f "$file")" ]; then
				status_pass "Symlink $file points to an existing file"
			else
				status_fail "Symlink $file points to a non-existent file"
				has_failure=1
			fi

			# Skip symlinks
			continue
		fi

		if is_in_exec_path "$file"; then
			exec_checked=$((exec_checked + 1))

			local ret_exec=0
			if [ -f "$test_version_script" ]; then
				check_exec "$file" 1 || ret_exec=$?
			else
				check_exec "$file" || ret_exec=$?
				if [ "$ret_exec" = 2 ]; then
					version_missing=$((version_missing + 1))
				fi
			fi

			if [ "$ret_exec" = 1 ]; then
				has_failure=1
			fi
		fi

		# Skip non-ELF files
		if ! file "$file" | grep -q "ELF"; then
			continue
		fi

		if file "$file" | grep -q "eBPF"; then
			status_pass "Binary $file is eBPF object (not stripped and hardcoded paths are allowed)"
			continue
		fi

		check_hardcoded_paths "$file"

		if file "$file" | grep 'not stripped'; then
			status_warn "Binary $file is not stripped"
		else
			status_pass "Binary $file is stripped"
		fi

		if ! check_text_relocations "$file"; then
			has_failure=1
		fi

		if ! check_linked_libs "$file"; then
			has_failure=1
		fi

		if is_in_lib_path "$file" && ! check_lib "$file"; then
			has_failure=1
		fi
	done

	if [ -f "$test_version_script" ]; then
		if sh "$test_version_script" "$PKG_NAME" "$PKG_VERSION"; then
			status_pass "Version check override"
		else
			status_fail "Version check override"
			has_failure=1
		fi
	else
		status_skip "Version check override"

		# Fail if all executables are missing correct versions
		if [ "$exec_checked" -gt 0 ]; then
			if [ "$exec_checked" -eq "$version_missing" ]; then
				err "No executables in the package provided version $PKG_VERSION"
				has_failure=1
			elif [ "$version_missing" -gt 0 ]; then
				warn "$version_missing/$exec_checked executables are missing version $PKG_VERSION"
			fi
		fi
	fi

	if [ "$has_failure" = 1 ]; then
		err "Generic tests failed"
		return 1
	fi

	success "Generic tests passed"
	return 0
}

if is_opkg; then
	echo "src/gz packages_ci file:///ci" >> /etc/opkg/distfeeds.conf
	# Disable checking signature for all opkg feeds, since it doesn't look like
	# it's possible to do it for the local feed only, which has signing removed.
	# This fixes running CI tests.
	sed -i '/check_signature/d' /etc/opkg.conf
	opkg update
	opkg install $TEST_PACKAGES
elif is_apk; then
	echo "/ci/packages.adb" >> /etc/apk/repositories.d/distfeeds.list
	# The local feed is not signed, so apk ignores it unless untrusted
	# packages are allowed, and then installs dependencies of the tested
	# packages from the online feeds instead.
	echo "allow-untrusted" >> /etc/apk/config
	apk update
	apk add $TEST_PACKAGES
fi

if generic_tests_enabled && generic_tests_forced; then
	warn 'Generic tests are enabled and forced'
elif generic_tests_enabled; then
	warn 'Generic tests are enabled'
else
	warn 'Generic tests are disabled'
fi

RET=0
for PKG in /ci/*.[ai]pk; do
	if is_opkg; then
		tar -xzOf "$PKG" ./control.tar.gz | tar xzf - ./control
		# package name including variant
		PKG_NAME=$(sed -ne 's#^Package: \(.*\)$#\1#p' ./control)
		# package version without release
		PKG_VERSION=$(sed -ne 's#^Version: \(.*\)$#\1#p' ./control)
		PKG_VERSION="${PKG_VERSION%-[!-]*}"
		# package source containing test.sh script
		PKG_SOURCE=$(sed -ne 's#^Source: \(.*\)$#\1#p' ./control)
		PKG_SOURCE="${PKG_SOURCE#/feed/}"
	elif is_apk; then
		# package name including variant
		PKG_NAME=$(apk adbdump --format json "$PKG" | jsonfilter -e '@["info"]["name"]')
		# package version without release
		PKG_VERSION=$(apk adbdump --format json "$PKG" | jsonfilter -e '@["info"]["version"]')
		PKG_VERSION="${PKG_VERSION%-[!-]*}"
		# package source containing test.sh script
		PKG_SOURCE=$(apk adbdump --format json "$PKG" | jsonfilter -e '@["info"]["origin"]')
		PKG_SOURCE="${PKG_SOURCE#/feed/}"
	fi

	echo
	info "Testing package version $PKG_VERSION from $PKG_SOURCE"

	if ! [ -d "/ci/$PKG_SOURCE" ]; then
		err "$PKG_SOURCE is not a directory"
		RET=1
		continue
	fi

	PRE_TEST_SCRIPT="/ci/$PKG_SOURCE/pre-test.sh"
	TEST_SCRIPT="/ci/$PKG_SOURCE/test.sh"
	TEST_VERSION_SCRIPT="/ci/$PKG_SOURCE/test-version.sh"
	[ -f "$PRE_TEST_SCRIPT" ] && warn "Pre-test script found"
	[ -f "$TEST_SCRIPT" ] && warn "Test script found"
	[ -f "$TEST_VERSION_SCRIPT" ] && warn "Version test override script found"

	export PKG_NAME PKG_VERSION CI_HELPERS

	if [ -f "$PRE_TEST_SCRIPT" ]; then
		info 'Use the package-specific pre-test.sh'
		if sh "$PRE_TEST_SCRIPT" "$PKG_NAME" "$PKG_VERSION"; then
			success 'Pre-test passed'
		else
			err 'Pre-test failed'
			RET=1
			continue
		fi
	else
		info 'No pre-test.sh script available'
	fi

	if is_opkg; then
		opkg install "$PKG"
	elif is_apk; then
		apk add --allow-untrusted "$PKG"
	fi

	if generic_tests_enabled && ( generic_tests_forced || [ ! -f "$TEST_SCRIPT" ] ); then
		warn 'Use generic tests'
		if ! do_generic_tests "$TEST_VERSION_SCRIPT"; then
			RET=1
		fi
	fi

	if [ -f "$TEST_SCRIPT" ]; then
		info 'Use the package-specific test.sh'
		if sh "$TEST_SCRIPT" "$PKG_NAME" "$PKG_VERSION"; then
			success 'Test passed'
		else
			err 'Test failed'
			RET=1
		fi
	fi

	# Don't remove test packages
	if [[ " ${TEST_PACKAGES} " =~ " ${PKG_NAME} " ]]; then
		continue
	fi

	if is_opkg; then
		opkg remove "$PKG_NAME" --autoremove --force-remove || true
	elif is_apk; then
		apk del "$PKG_NAME" || true
	fi
done

# Clear package name for log output so as not to confused users with the final
# output.
PKG_NAME=
export PKG_NAME

echo
if [ "$RET" = 0 ]; then
	success 'All tests passed'
else
	err 'Some tests failed'
fi
exit $RET
