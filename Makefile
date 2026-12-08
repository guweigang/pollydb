V ?= v

.PHONY: build test polly agentview pollyd ai_pr_demo
build test polly agentview pollyd ai_pr_demo:
	mkdir -p build
	"$(V)" -o "build/.runner-$@" run scripts/build.v $@ $(V_ARGS)
