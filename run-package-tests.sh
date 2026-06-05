#!/bin/bash

# Vibe Unity Package Test Suite
# Runs package tests in sequence. REQUIRES a live Unity Editor with this
# project open (the file-watcher + compilation controller must be running);
# without it the compile/scene tests cannot be verified and the suite fails.

set -uo pipefail

echo "================================================"
echo "Vibe Unity Package Test Suite"
echo "================================================"
echo ""

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test counters
TESTS_PASSED=0
TESTS_FAILED=0

pass() { echo -e "${GREEN}[PASS]${NC} $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; TESTS_FAILED=$((TESTS_FAILED + 1)); }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

print_test_header() {
    echo ""
    echo "================================================"
    echo "TEST $1: $2"
    echo "================================================"
}

# check_result <actual_exit> <expected_exit> <message>
check_result() {
    if [ "$1" -eq "$2" ]; then
        pass "$3"
    else
        fail "$3 (Expected exit: $2, Got: $1)"
    fi
}

# Always clean up generated test artifacts, even on early exit.
cleanup_artifacts() {
    rm -f Assets/Scripts/TestValidScript.cs Assets/Scripts/TestValidScript.cs.meta
    rm -f Assets/Scripts/TestErrorScript.cs Assets/Scripts/TestErrorScript.cs.meta
    rm -f Assets/Scenes/TestUIScene.unity Assets/Scenes/TestUIScene.unity.meta
    rm -f .vibe-unity/commands/test-ui-scene.json
    rm -rf .vibe-unity/commands/processed/*test-ui-scene* 2>/dev/null
}
trap cleanup_artifacts EXIT

# --- Preflight: confirm a live Unity is reachable -------------------------
# The suite cannot verify compilation or scene creation without Unity running.
# We treat absence as a hard failure rather than silently "passing".
print_test_header "0" "Preflight - Unity availability"
UNITY_AVAILABLE=0
if command -v powershell.exe >/dev/null 2>&1; then
    if powershell.exe -NoProfile -Command "exit ((Get-Process -Name 'Unity' -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0 ? 0 : 1)" >/dev/null 2>&1; then
        UNITY_AVAILABLE=1
    fi
elif pgrep -x Unity >/dev/null 2>&1; then
    UNITY_AVAILABLE=1
fi
if [ "$UNITY_AVAILABLE" -eq 1 ]; then
    pass "Unity Editor process detected"
else
    fail "No Unity Editor detected - compile/scene tests below cannot be verified"
    warn "Open this project in Unity and re-run; the suite is not a valid release gate without it."
fi

# --- TEST 1: Valid Script Compilation -------------------------------------
print_test_header "1" "Valid Script Compilation"

echo "Creating valid test script..."
mkdir -p Assets/Scripts
cat > Assets/Scripts/TestValidScript.cs << 'EOF'
using UnityEngine;

public class TestValidScript : MonoBehaviour
{
    void Start()
    {
        Debug.Log("Test script compiled successfully!");
    }
}
EOF

echo "Running compilation check..."
./claude-compile-check.sh
check_result $? 0 "Valid script should compile without errors"

echo "Checking compilation status file..."
if [ -f .vibe-unity/status/compilation.json ]; then
    STATUS=$(grep -o '"status":"[^"]*"' .vibe-unity/status/compilation.json | cut -d'"' -f4)
    if [ "$STATUS" = "complete" ]; then
        pass "Compilation status shows 'complete'"
    else
        fail "Compilation status is '$STATUS' (expected 'complete')"
    fi
else
    fail "Compilation status file not found"
fi

# --- TEST 2: Script with Compilation Error --------------------------------
print_test_header "2" "Script with Compilation Error"

echo "Creating script with intentional error..."
cat > Assets/Scripts/TestErrorScript.cs << 'EOF'
using UnityEngine;

public class TestErrorScript : MonoBehaviour
{
    void Start()
    {
        Debug.Log("This has an error" // Missing semicolon and closing paren
    }
}
EOF

echo "Running compilation check..."
./claude-compile-check.sh 2>/dev/null
check_result $? 1 "Script with errors should fail compilation"

# Remove the error script before the scene test so it doesn't block later compiles.
rm -f Assets/Scripts/TestErrorScript.cs Assets/Scripts/TestErrorScript.cs.meta

# --- TEST 3: Scene Creation with UI Elements ------------------------------
print_test_header "3" "Scene Creation with UI Elements"

echo "Creating test scene JSON command..."
mkdir -p .vibe-unity/commands
cat > .vibe-unity/commands/test-ui-scene.json << 'EOF'
{
  "commands": [
    { "action": "create-scene", "name": "TestUIScene", "path": "Assets/Scenes" },
    { "action": "add-canvas", "name": "MainCanvas" },
    { "action": "add-button", "name": "TestButton", "parent": "MainCanvas", "text": "Click Me" }
  ]
}
EOF

echo "Waiting for Unity to process command (up to 15s)..."
LOG=.vibe-unity/commands/logs/latest.log
SCENE=Assets/Scenes/TestUIScene.unity
scene_status="TIMEOUT"
for _ in $(seq 1 15); do
    if [ -f "$LOG" ] && grep -q "SUCCESS" "$LOG" 2>/dev/null; then scene_status="SUCCESS"; break; fi
    if [ -f "$LOG" ] && grep -q "FAILURE" "$LOG" 2>/dev/null; then scene_status="FAILURE"; break; fi
    sleep 1
done

case "$scene_status" in
    SUCCESS) pass "Scene creation logged SUCCESS" ;;
    FAILURE)
        fail "Scene creation logged FAILURE"
        grep -A5 "FAIL" "$LOG" 2>/dev/null | sed 's/^/    /'
        ;;
    *)
        fail "Scene creation not confirmed within timeout (Unity not processing commands?)"
        [ -f "$LOG" ] && { echo "Last log lines:"; tail -10 "$LOG" | sed 's/^/    /'; } || echo "    (no log file produced)"
        ;;
esac

if [ -f "$SCENE" ]; then
    pass "Scene file created on disk"
else
    fail "Scene file not found on disk ($SCENE)"
fi

# --- Final Summary --------------------------------------------------------
echo ""
echo "================================================"
echo "TEST SUMMARY"
echo "================================================"
echo -e "Tests Passed: ${GREEN}${TESTS_PASSED}${NC}"
echo -e "Tests Failed: ${RED}${TESTS_FAILED}${NC}"

if [ "$TESTS_FAILED" -eq 0 ]; then
    echo ""
    echo -e "${GREEN}All tests passed. Package behaves correctly in this environment.${NC}"
    exit 0
else
    echo ""
    echo -e "${RED}Some tests failed. Do not release until resolved.${NC}"
    exit 1
fi
