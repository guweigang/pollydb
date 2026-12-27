V ?= v
.DEFAULT_GOAL := build

.PHONY: verify-v-pin
verify-v-pin:
	@python3 scripts/verify_v_pin.py "$(V)" .github/workflows/build.yml

build headless pollyd: verify-v-pin

.PHONY: build headless test polly agentview pollyd pollyapp pollyapp-macos pollyapp-windows ai_pr_demo clean-demos
build headless test polly agentview pollyd pollyapp ai_pr_demo:
	mkdir -p build
	"$(V)" -o "build/.runner-$@" run scripts/build.v $@ $(V_ARGS)

clean-demos:
	rm -f build/agentview build/agentview.exe build/ai_pr_demo build/ai_pr_demo.exe
	rm -f build/demos/agentview build/demos/agentview.exe build/demos/ai_pr_demo build/demos/ai_pr_demo.exe
	rm -f build/.runner-agentview build/.runner-agentview.exe build/.runner-ai_pr_demo build/.runner-ai_pr_demo.exe

.PHONY: studio-pg
studio-pg:
	mkdir -p build
	"$(V)" -o build/studio-pg cmd/studio_pg

pollyapp-macos:
	bash scripts/package_macos_app.sh

pollyapp-windows:
	powershell -ExecutionPolicy Bypass -File scripts/package_windows_app.ps1
