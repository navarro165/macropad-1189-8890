#!/bin/sh
# Builds the macropad tool using only the Xcode Command Line Tools.
set -e
cd "$(dirname "$0")"
swiftc -O macropad.swift -o macropad -framework IOKit -framework IOUSBHost
echo "built ./macropad"
