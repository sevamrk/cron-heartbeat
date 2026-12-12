.PHONY: test lint
test:
	bash tests/run.sh
lint:
	bash -n wrap.sh && bash -n watchdog.sh
