IMG ?= vfio-dp
TAG ?= v2.1.0
PLATFORM ?= linux/amd64
BINARY := bin/vfio-dp

.PHONY: all build fmt vet test image push clean

all: build

fmt:
	go fmt ./...

vet:
	go vet ./...

build:
	CGO_ENABLED=0 go build -mod=readonly -trimpath -ldflags="-s -w" -o $(BINARY) .

test:
	go test -mod=readonly -race -count=1 ./...

image:
	docker build --platform $(PLATFORM) -t $(IMG):$(TAG) .

push:
	docker push $(IMG):$(TAG)

clean:
	rm -rf bin
