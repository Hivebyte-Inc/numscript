wasm:
	cd wasm && GOOS=wasip1 GOARCH=wasm go build -buildmode=c-shared -trimpath -buildvcs=false -ldflags="-s -w" -o ../priv/numscript.wasm .
	sha256sum priv/numscript.wasm > priv/numscript.wasm.sha256

.PHONY: wasm
