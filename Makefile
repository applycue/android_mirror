.PHONY: all server build app run test clean

all: app

server:
	./scripts/build_server.sh

build: server
	swift build

app:
	./scripts/package_app.sh

run: build
	swift run AndroidMirror

test: server
	swift test

clean:
	swift package clean
	rm -rf build .build
