#!/bin/bash
# Compile the shipped probe with only the watched bundle id redirected to the stand-in.
sed 's/com.openai.sky.dive/test.fm.skydive.standin/' "$1" > "$3.swift"
exec /usr/bin/swiftc "$3.swift" -o "$3"
