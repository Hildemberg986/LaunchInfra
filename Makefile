PACKAGE_NAME = launchinfra
VERSION = 2.10.0

# REGRA PADRÃO - não falha mesmo se arquivo não existir
all:
	@echo "Construindo $(PACKAGE_NAME) versão $(VERSION)..."
	@if [ -f launchinfra.sh ]; then chmod +x launchinfra.sh; fi
	@if [ -f launchinfra.py ]; then chmod +x launchinfra.py; fi
	@if [ -f launchinfra ]; then chmod +x launchinfra; fi
	@echo "Build concluído (projeto sem compilação)"

.PHONY: build
build:
	dpkg-buildpackage -us -uc -b

.PHONY: install-deps-build
install-deps-build:
	@echo "Instalando dependências de compilação..."
	sudo apt update
	sudo apt install -y devscripts debhelper build-essential

.PHONY: install-deps-runtime
install-deps-runtime:
	@echo "Instalando dependências de runtime..."
	sudo apt update
	sudo apt install -y nginx certbot python3-certbot-nginx bash-completion

.PHONY: install-deps
install-deps: install-deps-build install-deps-runtime
	@echo "✓ Todas as dependências instaladas!"

.PHONY: install
install:
	install -D src/launchinfra.sh $(DESTDIR)/usr/bin/launchinfra
	install -D src/lib/logging.sh $(DESTDIR)/usr/share/launchinfra/lib/logging.sh
	install -D src/lib/config.sh $(DESTDIR)/usr/share/launchinfra/lib/config.sh
	install -D src/lib/utils.sh $(DESTDIR)/usr/share/launchinfra/lib/utils.sh
	install -D src/lib/nginx_project.sh $(DESTDIR)/usr/share/launchinfra/lib/nginx_project.sh
	install -D src/lib/modifiers.sh $(DESTDIR)/usr/share/launchinfra/lib/modifiers.sh
	install -D src/lib/deploy_key.sh $(DESTDIR)/usr/share/launchinfra/lib/deploy_key.sh
	install -D src/lib/users.sh $(DESTDIR)/usr/share/launchinfra/lib/users.sh
	install -D src/lib/cli.sh $(DESTDIR)/usr/share/launchinfra/lib/cli.sh
	install -D -m 644 src/lib/workspace-guard.sh $(DESTDIR)/etc/launchinfra/workspace-guard.sh
	install -D src/bash-completion/launchinfra $(DESTDIR)/usr/share/bash-completion/completions/launchinfra
	install -d $(DESTDIR)/usr/share/launchinfra/snippets
	install -m 644 src/snippets/*.conf $(DESTDIR)/usr/share/launchinfra/snippets/

.PHONY: clean
clean:
	rm -rf debian/.debhelper debian/debhelper-build-stamp debian/files debian/launchinfra debian/*.substvars debian/*.buildinfo debian/*.changes
	rm -f ../$(PACKAGE_NAME)_*.deb
	rm -f launchinfra