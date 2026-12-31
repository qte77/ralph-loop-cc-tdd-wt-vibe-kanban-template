#!/bin/bash
# Run one test file with the scaffold adapter's test function. Called by
# tdd_lock.sh under timeout. Usage: scaffold_test.sh ADAPTER_FILE TEST_FILE
# shellcheck source=/dev/null
source "$1"
_scaffold_test "$2"
