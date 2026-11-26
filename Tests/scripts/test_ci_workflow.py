#!/usr/bin/env python3
"""
Test that ci.yml enforces the documented gate: the PathChanger scheme test action
running the ReleaseTesting configuration with device and privileged tests disabled.
"""

import sys
import os


def load_ci_workflow():
    """Load ci.yml from the repository root."""
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ci_path = os.path.join(repo_root, '.github', 'workflows', 'ci.yml')
    
    if not os.path.exists(ci_path):
        raise FileNotFoundError(f"ci.yml not found at {ci_path}")
    
    with open(ci_path, 'r') as f:
        content = f.read()
    
    return content


def test_ci_workflow():
    """Test that ci.yml enforces the documented gate."""
    raw_content = load_ci_workflow()
    
    print("Verifying ci.yml gates...")
    
    # String-based checks (works without PyYAML)
    lines = raw_content.split('\n')
    test_step_start = None
    for i, line in enumerate(lines):
        if 'Run Unit Tests' in line and 'name:' in line:
            test_step_start = i
            break
    
    if test_step_start is None:
        print("ERROR: 'Run Unit Tests' step not found")
        sys.exit(1)
    
    # Find the end of the test step (next step marker or EOF)
    test_step_end = test_step_start + 1
    for i in range(test_step_start + 1, len(lines)):
        # Next step starts with "    - name:" at same indentation
        if lines[i].startswith('    - name:'):
            test_step_end = i
            break
        # Or a comment section with "    #"
        if lines[i].strip().startswith('#') and not lines[i].startswith('        #'):
            test_step_end = i
            break
    
    test_step_block = '\n'.join(lines[test_step_start:test_step_end])
    
    # M1: Check continue-on-error not set for test step
    if 'continue-on-error: true' in test_step_block:
        print("FAIL (M1): Test step has continue-on-error: true")
        sys.exit(1)
    print("✓ PASS (M1): Test step does not have continue-on-error")
    
    # M2: Check no || true in run command (only within the run: block)
    if 'run:' in test_step_block:
        run_start = test_step_block.index('run:')
        run_block = test_step_block[run_start:]
        # Find where the run block ends (next key at same level)
        lines_in_run = run_block.split('\n')
        run_content = []
        for line in lines_in_run[1:]:  # Skip the "run:" line itself
            # Stop at next sibling key (not indented under run)
            if line and not line.startswith('      ') and line.strip():
                break
            run_content.append(line)
        run_text = '\n'.join(run_content)
        
        if '|| true' in run_text:
            print(f"FAIL (M2): Test step command contains '|| true'")
            print(f"Debug: run block =\n{run_text[:200]}")
            sys.exit(1)
    print("✓ PASS (M2): Test step command does not contain '|| true'")
    
    # M3: Check PATHCHANGER_RUN_DEVICE_TESTS is '0'
    if 'PATHCHANGER_RUN_DEVICE_TESTS: "0"' not in test_step_block and "PATHCHANGER_RUN_DEVICE_TESTS: '0'" not in test_step_block:
        print(f"FAIL (M3): PATHCHANGER_RUN_DEVICE_TESTS is not '0'")
        print(f"Test step block:\n{test_step_block[:500]}")
        sys.exit(1)
    print("✓ PASS (M3): PATHCHANGER_RUN_DEVICE_TESTS is '0'")
    
    # Check PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'
    if 'PATHCHANGER_RUN_PRIVILEGED_TESTS: "0"' not in test_step_block and "PATHCHANGER_RUN_PRIVILEGED_TESTS: '0'" not in test_step_block:
        print(f"FAIL: PATHCHANGER_RUN_PRIVILEGED_TESTS is not '0'")
        sys.exit(1)
    print("✓ PASS: PATHCHANGER_RUN_PRIVILEGED_TESTS is '0'")
    
    # Check xcodebuild usage
    if 'xcodebuild test' not in test_step_block:
        print("FAIL: Test step does not use 'xcodebuild test'")
        sys.exit(1)
    print("✓ PASS: Test step uses 'xcodebuild test'")
    
    # Check scheme
    if '-scheme PathChanger' not in test_step_block:
        print("FAIL: Test step does not specify '-scheme PathChanger'")
        sys.exit(1)
    print("✓ PASS: Test step specifies '-scheme PathChanger'")
    
    # Check configuration
    if '-configuration ReleaseTesting' not in test_step_block:
        print("FAIL: Test step does not specify '-configuration ReleaseTesting'")
        sys.exit(1)
    print("✓ PASS: Test step specifies '-configuration ReleaseTesting'")
    
    # Check project
    if '-project PathChanger.xcodeproj' not in test_step_block:
        print("FAIL: Test step does not specify '-project PathChanger.xcodeproj'")
        sys.exit(1)
    print("✓ PASS: Test step specifies '-project PathChanger.xcodeproj'")
    
    print("\n✓ All CI workflow gates verified!")
    return 0


if __name__ == '__main__':
    sys.exit(test_ci_workflow())
