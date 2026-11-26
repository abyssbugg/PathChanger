#!/usr/bin/env python3
"""
Test that ci.yml enforces the documented gate: the PathChanger scheme test action
running the ReleaseTesting configuration with device and privileged tests disabled.

This test loads ci.yml and asserts:
1. There is a test step invoking the PathChanger scheme test action via xcodebuild
2. The step is NOT continue-on-error and has no '|| true'
3. PATHCHANGER_RUN_DEVICE_TESTS and PATHCHANGER_RUN_PRIVILEGED_TESTS are set to '0'
4. The configuration is ReleaseTesting (from the scheme definition)

Mutation probes that must each be caught:
- M1: add continue-on-error: true to the test step
- M2: append '|| true' to the test command
- M3: set PATHCHANGER_RUN_DEVICE_TESTS to '1'
"""

import sys
import os

try:
    import yaml
    HAS_YAML = True
except ImportError:
    HAS_YAML = False


def parse_yaml_minimal(content):
    """Minimal YAML parser when PyYAML is not available."""
    result = {}
    current_key = None
    lines = content.split('\n')
    
    for i, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith('#'):
            continue
        
        # Simple key: value parsing at top level
        if ':' in stripped and not stripped.startswith(' '):
            key, value = stripped.split(':', 1)
            result[key.strip()] = value.strip()
    
    return result


def load_ci_workflow():
    """Load ci.yml from the repository root."""
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ci_path = os.path.join(repo_root, '.github', 'workflows', 'ci.yml')
    
    if not os.path.exists(ci_path):
        raise FileNotFoundError(f"ci.yml not found at {ci_path}")
    
    with open(ci_path, 'r') as f:
        content = f.read()
    
    if HAS_YAML:
        return yaml.safe_load(content), content
    else:
        # Return raw content for manual parsing
        return None, content


def test_ci_workflow():
    """Test that ci.yml enforces the documented gate."""
    workflow, raw_content = load_ci_workflow()
    
    if HAS_YAML and workflow is None:
        print("ERROR: Failed to parse ci.yml with PyYAML")
        sys.exit(1)
    
    # Parse with PyYAML if available, otherwise use string checks
    if HAS_YAML:
        # Find the build job
        jobs = workflow.get('jobs', {})
        build_job = jobs.get('build', {})
        
        if not build_job:
            print("ERROR: No 'build' job found in ci.yml")
            sys.exit(1)
        
        # Find the test step
        steps = build_job.get('steps', [])
        test_step = None
        for step in steps:
            if 'name' in step and 'Unit Tests' in step.get('name', ''):
                test_step = step
                break
        
        if not test_step:
            print("ERROR: No 'Run Unit Tests' step found in build job")
            sys.exit(1)
        
        # M1: Check continue-on-error not set
        if test_step.get('continue-on-error', False):
            print("FAIL (M1): Test step has continue-on-error: true")
            sys.exit(1)
        print("PASS: Test step does not have continue-on-error")
        
        # M2: Check no || true in run command
        run_cmd = test_step.get('run', '')
        if '|| true' in run_cmd:
            print("FAIL (M2): Test step command contains '|| true'")
            sys.exit(1)
        print("PASS: Test step command does not contain '|| true'")
        
        # M3: Check PATHCHANGER_RUN_DEVICE_TESTS is '0'
        env = test_step.get('env', {})
        if env.get('PATHCHANGER_RUN_DEVICE_TESTS') != '0':
            print(f"FAIL (M3): PATHCHANGER_RUN_DEVICE_TESTS={env.get('PATHCHANGER_RUN_DEVICE_TESTS')}, expected '0'")
            sys.exit(1)
        print("PASS: PATHCHANGER_RUN_DEVICE_TESTS is '0'")
        
        # Check PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'
        if env.get('PATHCHANGER_RUN_PRIVILEGED_TESTS') != '0':
            print(f"FAIL: PATHCHANGER_RUN_PRIVILEGED_TESTS={env.get('PATHCHANGER_RUN_PRIVILEGED_TESTS')}, expected '0'")
            sys.exit(1)
        print("PASS: PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'")
        
        # Check xcodebuild with correct scheme and configuration
        if 'xcodebuild' not in run_cmd:
            print("FAIL: Test step does not use xcodebuild")
            sys.exit(1)
        print("PASS: Test step uses xcodebuild")
        
        if 'PathChanger.xcodeproj' not in run_cmd:
            print("FAIL: Test step does not reference PathChanger.xcodeproj")
            sys.exit(1)
        print("PASS: Test step references PathChanger.xcodeproj")
        
        if '-scheme PathChanger' not in run_cmd:
            print("FAIL: Test step does not specify -scheme PathChanger")
            sys.exit(1)
        print("PASS: Test step specifies -scheme PathChanger")
        
        if '-configuration ReleaseTesting' not in run_cmd:
            print("FAIL: Test step does not specify -configuration ReleaseTesting")
            sys.exit(1)
        print("PASS: Test step specifies -configuration ReleaseTesting")
        
    else:
        # String-based checks when PyYAML is unavailable
        print("WARNING: PyYAML not available; using string-based verification")
        
        # M1: Check continue-on-error not set for test step
        if 'continue-on-error: true' in raw_content and 'Run Unit Tests' in raw_content:
            # Simple heuristic: check if continue-on-error appears near Unit Tests
            lines = raw_content.split('\n')
            for i, line in enumerate(lines):
                if 'Run Unit Tests' in line:
                    # Check next 5 lines for continue-on-error
                    for j in range(i, min(i+5, len(lines))):
                        if 'continue-on-error: true' in lines[j]:
                            print("FAIL (M1): Test step has continue-on-error: true")
                            sys.exit(1)
        print("PASS: Test step does not have continue-on-error")
        
        # M2: Check no || true in run command for test step
        if '|| true' in raw_content:
            lines = raw_content.split('\n')
            for i, line in enumerate(lines):
                if 'Run Unit Tests' in line:
                    # Check the run command block (next 10 lines)
                    for j in range(i, min(i+10, len(lines))):
                        if 'run:' in lines[j]:
                            # Look for || true after run:
                            for k in range(j, min(j+15, len(lines))):
                                if '|| true' in lines[k]:
                                    print("FAIL (M2): Test step command contains '|| true'")
                                    sys.exit(1)
        print("PASS: Test step command does not contain '|| true'")
        
        # M3: Check PATHCHANGER_RUN_DEVICE_TESTS is '0'
        if 'PATHCHANGER_RUN_DEVICE_TESTS:' in raw_content:
            if 'PATHCHANGER_RUN_DEVICE_TESTS: "0"' not in raw_content and "PATHCHANGER_RUN_DEVICE_TESTS: '0'" not in raw_content:
                print("FAIL (M3): PATHCHANGER_RUN_DEVICE_TESTS is not '0'")
                sys.exit(1)
        print("PASS: PATHCHANGER_RUN_DEVICE_TESTS is '0'")
        
        # Check PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'
        if 'PATHCHANGER_RUN_PRIVILEGED_TESTS: "0"' not in raw_content and "PATHCHANGER_RUN_PRIVILEGED_TESTS: '0'" not in raw_content:
            print("FAIL: PATHCHANGER_RUN_PRIVILEGED_TESTS is not '0'")
            sys.exit(1)
        print("PASS: PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'")
        
        # Check xcodebuild usage
        if 'xcodebuild test' not in raw_content:
            print("FAIL: CI workflow does not use xcodebuild test")
            sys.exit(1)
        print("PASS: CI workflow uses xcodebuild test")
        
        # Check configuration
        if '-configuration ReleaseTesting' not in raw_content:
            print("FAIL: CI workflow does not specify ReleaseTesting configuration")
            sys.exit(1)
        print("PASS: CI workflow specifies ReleaseTesting configuration")
    
    print("\nAll tests passed!")
    return 0


if __name__ == '__main__':
    sys.exit(test_ci_workflow())
