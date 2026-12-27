#!/bin/bash

set -ex

odin build cmd/omf-tui -collection:omf=internal -out:omf-tui.exe
odin build cmd/omf-acp -collection:omf=internal -out:omf-acp.exe
ls -ahl
