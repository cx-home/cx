# Makefile — a cx migration project (written by `cx migration new`). Every target is one
# `cx migration` call (cx-platform-flow flow.md §4.32); CX is the cx pins.cxd names.
CX ?= cx

.PHONY: check status scenarios measure-check manifests pin
check:
	$(CX) migration check --allow-all
status:
	$(CX) migration status --allow-read --allow-subprocess
scenarios:
	$(CX) migration scenarios $(SCENARIOS) --allow-all
measure-check:
	$(CX) migration measure-check --allow-all
manifests:
	$(CX) migration manifests --allow-read --allow-write
pin:
	$(CX) migration pin $(SHA) --allow-all
