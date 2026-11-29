# Local development helpers.
#
# The application entry point lives at ./main.go (package main at the module
# root), which is the layout the assessment's required structure specifies.

BINARY := much-to-do
IMAGE  := starttech-backend-api

.PHONY: run build clean tidy fmt vet test integration-test generate-docs docker-build docker-run

## run: start the API locally, regenerating Swagger docs first
run: generate-docs
	go run ./main.go

## build: compile the binary into ./bin
build:
	mkdir -p ./bin
	go build -trimpath -ldflags="-s -w" -o ./bin/$(BINARY) ./main.go

## clean: remove build artefacts
clean:
	rm -rf ./bin

## tidy: prune and sync go.mod / go.sum
tidy:
	go mod tidy

## fmt: format all Go source
fmt:
	go fmt ./...

## vet: run the standard static checks
vet:
	go vet ./...

## test: unit tests - the same command the backend pipeline runs
test:
	go test ./...

## integration-test: tests that need a live MongoDB
integration-test:
	go test -tags=integration -v ./...

## generate-docs: regenerate the Swagger definitions from annotations
generate-docs:
	swag init -g ./main.go -o ./docs

## docker-build: build the container image locally
docker-build:
	docker build -t $(IMAGE):local .

## docker-run: run the image against an .env file in this directory
docker-run:
	docker run --rm -p 8080:8080 --env-file .env $(IMAGE):local
