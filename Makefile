V ?= v

.PHONY: build test polly agentview pollyd
build test polly agentview pollyd:
	mkdir -p build
	"$(V)" -o "build/.runner-$@" run scripts/build.v $@ $(V_ARGS)
