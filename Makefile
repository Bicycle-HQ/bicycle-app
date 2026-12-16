# Rebuild an island web app and copy its dist/ into the resources the app loads.
# Re-run a target after changing that island or islands/shared.

ISLANDS := islands
RES := Sources/CanvasMac/Resources

define bundle
	cd $(ISLANDS)/$(1) && npm ci && npm run build
	rm -rf $(RES)/$(2)
	mkdir -p $(RES)/$(2)
	cp -R $(ISLANDS)/$(1)/dist/. $(RES)/$(2)/
endef

.PHONY: island-bundle openui-bundle document-bundle
island-bundle:
	$(call bundle,excalidraw-island,ExcalidrawIsland)
openui-bundle:
	$(call bundle,openui-island,OpenUIIsland)
document-bundle:
	$(call bundle,document-island,DocumentIsland)
