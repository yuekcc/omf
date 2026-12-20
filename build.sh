#!/bin/bash

set -ex

odin build omf-tui
odin build omf-acp
ls -ahl
