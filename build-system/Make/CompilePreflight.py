import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

from BuildEnvironment import get_clean_env


def changed_packages(base):
    changed = subprocess.check_output(['git', 'diff', '--no-renames', '--name-only', '-z', base + '...HEAD', '--'])
    ignored = [
        Path(line.strip())
        for line in Path('.bazelignore').read_text(encoding='utf-8').splitlines()
        if line.strip() and not line.lstrip().startswith('#')
    ]
    packages = set()
    for path in changed.split(b'\0'):
        if not path:
            continue
        for parent in Path(os.fsdecode(path)).parents:
            if parent == Path('.') or any(parent.is_relative_to(prefix) for prefix in ignored):
                break
            if (parent / 'BUILD').is_file() or (parent / 'BUILD.bazel').is_file():
                packages.add(parent.as_posix())
                break
    return sorted(packages)


def run(command_line, base):
    packages = changed_packages(base)
    if not packages:
        print('Compile preflight: no changed Bazel packages')
        return

    patterns = ' '.join(json.dumps(f'//{package}:all') for package in packages)
    library_kind = '(_library|_library_group|_staticlib|_sharedlib) rule$'
    # Check direct consumers in the app graph for every changed library,
    # including when the diff changes an API without touching its call sites.
    # Also check the app entry libraries up to one additional hop away.
    query = (
        f'let changed = kind("{library_kind}", set({patterns})) '
        'in let app = //Telegram:Lib '
        'in let affected = $changed union rdeps($app, $changed, 1) '
        'union (rdeps($app, $changed, 2) intersect set(//submodules/TelegramUI:TelegramUI //Telegram:Lib)) '
        f'in kind("{library_kind}", $affected) except attr("testonly", "^(1|true)$", $affected)'
    )
    print(f'Compile preflight packages ({base}...HEAD):\n  ' + '\n  '.join(packages), flush=True)
    query_started = time.monotonic()
    result = subprocess.check_output(
        [command_line.build_environment.bazel_path, *command_line.get_startup_bazel_arguments(),
         'query', '--noimplicit_deps', '--notool_deps', '--output=xml', query],
        env=get_clean_env(),
    )
    print(f'Compile preflight query: {time.monotonic() - query_started:.1f} s', flush=True)
    # Bazel query includes manual targets in wildcard results. Some are entry
    # points that only compile with their owning bundle's platform transition.
    targets = []
    skipped = []
    for target in ET.fromstring(result).findall('rule'):
        label = target.attrib['name']
        if target.find("./list[@name='tags']/string[@value='manual']") is None:
            targets.append(label)
        else:
            skipped.append(label)
    if skipped:
        print('Compile preflight skipped manual targets:\n  ' + '\n  '.join(sorted(skipped)), flush=True)
    if not targets:
        print('Compile preflight: no compile targets in changed packages')
        return

    labels = sorted(targets)
    print('Compile preflight targets:\n  ' + '\n  '.join(labels), flush=True)

    app_build = Path('Telegram/BUILD').read_text(encoding='utf-8')
    minimum_os = re.search(r'^minimum_os_version = "([0-9.]+)"$', app_build, re.MULTILINE)
    if minimum_os is None:
        raise ValueError('Could not read the iOS deployment target from Telegram/BUILD')
    with tempfile.TemporaryDirectory(prefix='iogram_preflight_', dir='build-system') as directory:
        package = Path(directory).resolve().relative_to(Path.cwd())
        (package / 'BUILD.bazel').write_text(
            'load("//build-system/bazel-utils:compile_preflight.bzl", "compile_preflight")\n'
            'compile_preflight(\n'
            '    name = "compile",\n'
            f'    minimum_os_version = "{minimum_os[1]}",\n'
            f'    libraries = {json.dumps(labels)},\n'
            ')\n',
            encoding='utf-8',
        )
        command_line.set_custom_target(f'//{package.as_posix()}:compile')
        # Allow the temporary aggregate to depend on package-private libraries.
        # Swift compiler options come from the normal build and target copts.
        command_line.invoke_build(extra_build_arguments=['--nocheck_visibility'])
