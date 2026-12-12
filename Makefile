ODIN ?= odin
BIN  := build/example_app
PORT ?= 8080
COLL := -collection:lib=.

.PHONY: test check build-example run-example clean

test:
	$(ODIN) test http -vet

check:
	$(ODIN) check http -vet -no-entry-point
	$(ODIN) check example_app -vet $(COLL)

build-example:
	mkdir -p build
	$(ODIN) build example_app -vet $(COLL) -out:$(BIN)

run-example: build-example
	./$(BIN) $(PORT)

clean:
	rm -rf build
