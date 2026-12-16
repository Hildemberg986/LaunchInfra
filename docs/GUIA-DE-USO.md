# Guia de Uso — LaunchInfra

Guia prático para administradores de servidor/lab e desenvolvedores que usam o **LaunchInfra** no dia a dia.

> **Dica rápida no terminal:** a qualquer momento você pode rodar `launchinfra docs` (guia rápido passo a passo) ou `launchinfra --help` / `launchinfra <comando> --help` para ver exemplos práticos.

---

## 1. Preparar o Servidor (Novo ou Já em Produção)

Execute uma vez como `root`:

```bash
sudo launchinfra setup-nginx
```

- **Em servidor novo:** cria `/var/www/projetos`, `/var/www/letsencrypt` e configura o vhost `default` para responder ao desafio ACME do Let's Encrypt.
- **Em servidor já rodando:**
  - Audita se outro serviço (Apache, Caddy, etc.) ocupa as portas 80/443.
  - Faz backup automático em `/etc/launchinfra/backups/`.
  - Se já existir um `default` customizado, **não sobrescreve** — preserva os sites existentes para o LaunchInfra operar lado a lado (use `--force` apenas se quiser substituir o `default`).

---

## 2. Configurar Email e Domínio Padrão (por usuário)

Cada usuário configura uma única vez (sem `sudo`):

```bash
launchinfra config --email seu@email.com --domain seusite.com
launchinfra config --show
```

---

## 3. Publicar Sites, SPAs e APIs

| Cenário | Comando |
| --- | --- |
| Site estático com SSL | `launchinfra blog` |
| SPA (React/Vue/Vite) | `launchinfra painel --preset spa` |
| API / Container Docker na porta 3000 | `launchinfra api 3000 --preset api --domain api.seusite.com` |
| Publicar pasta já existente (sem copiar arquivos) | `launchinfra site --root /caminho/da/pasta --domain site.com` |
| Criar apenas em HTTP (sem SSL por enquanto) | `launchinfra staging 4000 --no-ssl` |
| Simular sem alterar nada | `launchinfra teste 3000 --dry-run` |

> **Segurança de pastas externas (`--root`):** usuários comuns só podem usar `--root` em pastas das quais são donos. Além disso, `launchinfra rm -y` **nunca** apaga diretórios externos fora de `/var/www/projetos/` — remove apenas o vhost do Nginx.

---

## 4. Emitir e Renovar Certificados SSL

- **Projeto criado sem SSL (`--no-ssl`) ou que falhou na emissão inicial:**
  ```bash
  launchinfra --renew meu-projeto --new
  ```
  *(Valida `EMAIL`, propagação de DNS, isola o `default` e emite o primeiro certificado. Use `--force` para ignorar aviso de DNS.)*

- **Renovar certificado já existente:**
  ```bash
  launchinfra --renew meu-projeto
  ```

- **Ver validade de todos os certificados:**
  ```bash
  launchinfra --check-ssl
  ```

---

## 5. Ver Portas em Uso (estilo `docker ps`)

```bash
launchinfra ports
```

Exibe uma tabela alinhada cruzando processos do sistema, containers Docker e projetos configurados no Nginx:

```text
PORT    PROTO  BIND            PID/PROCESS          CONTAINER / DOCKER       LAUNCHINFRA PROJECT
80      tcp    0.0.0.0         1042/nginx           -                        -
3000    tcp    0.0.0.0         4812/docker-proxy    meu-api (Up 2 hours)     api (api.lab.com)
5432    tcp    127.0.0.1       901/postgres         -                        -
```

---

## 6. Migrar Projetos e Vhosts Existentes

### Opção A — Pasta pronta no servidor
```bash
launchinfra meu-app --root /var/www/meu-app-antigo --domain app.exemplo.com
```

### Opção B — Adotar um vhost Nginx já existente
```bash
sudo launchinfra adopt meusite.conf meu-site --owner joao
```
- Faz backup do arquivo original em `/etc/launchinfra/backups/`.
- Copia para o padrão do LaunchInfra (`joao-meu-site`), injeta os marcadores para `launchinfra mod` funcionar e troca o symlink em `sites-enabled`.
- Roda `nginx -t` automaticamente e **faz rollback completo** se houver qualquer erro de sintaxe.
- Use `--dry-run` para simular antes de aplicar.

---

## 7. Organizador de Usuários para Lab (Admin com `sudo`)

Ideal para dar um ambiente isolado estilo "VM leve" a cada aluno ou desenvolvedor em qualquer servidor Linux.

### Passo 1 — Definir padrões uma única vez (opcional)
```bash
sudo launchinfra user defaults --quota 5G --dir-base /var/www/projetos --docker true
sudo launchinfra user defaults --show
```

### Passo 2 — Criar usuário (só informar o nome!)
```bash
sudo launchinfra user add joao
```

O que o comando faz automaticamente:
1. Cria o usuário Linux sem senha (login apenas via SSH) e **sem `sudo`** — adiciona apenas ao grupo `launchinfra` (e `docker`, se habilitado).
2. Cria e monta um **disco virtual ext4** do tamanho da cota (padrão `5G`) em `/var/www/projetos/joao`, registrado no `/etc/fstab` para sobreviver a reboots.
3. Aplica isolamento de permissões (`chmod 700` no `$HOME`, `chmod 750` com grupo `www-data` no workspace) e ativa a **trava de pasta em Bash puro** (`/etc/launchinfra/workspace-guard.sh`): o usuário pode rodar `node`, `npm`, `python3`, `git`, `docker`, `launchinfra`, criar e navegar em subpastas, mas não consegue sair do seu workspace.
4. Gera automaticamente uma **chave SSH Ed25519** em `/root/launchinfra-keys/joao_id_ed25519` pronta para entregar ao usuário (ou aceita `--ssh-key "..."` / `--ssh-key-file` se você já tiver a chave pública dele).
5. Respeita as regras existentes de `/etc/ssh/sshd_config` e `/etc/ssh/sshd_config.d/`, criando drop-in validado com `sshd -t` (com rollback em caso de erro) somente quando há `AllowGroups`/`AllowUsers` restritivo.

### Outros comandos de gerenciamento de usuários
```bash
sudo launchinfra user ls                       # Lista usuários, cotas, Docker e projetos
sudo launchinfra user info joao                # Uso de disco, chaves SSH e status
sudo launchinfra user key joao ls              # Lista chaves SSH do usuário
sudo launchinfra user key joao add "ssh-..."   # Adiciona chave pública extra
sudo launchinfra user key joao rm 2            # Remove chave #2
sudo launchinfra user rm joao                  # Remove do LaunchInfra e desativa vhosts
sudo launchinfra user rm joao --remove-files -y # Remove também disco virtual, arquivos e vhosts
```

---

## 8. Clonar Repositórios Privados do GitHub (Usuário sem `sudo`)

Dentro da sessão SSH, o próprio usuário gera uma **Deploy Key** para cada repositório privado:

```bash
launchinfra deploy-key meu-repo
```

O comando:
1. Gera a chave Ed25519 em `~/.ssh/deploy_meu-repo` (`chmod 600`).
2. Configura `~/.ssh/config` com `Host github-meu-repo` e `IdentitiesOnly yes`.
3. Imprime a chave pública pronta para colar em **GitHub → Repositório → Settings → Deploy keys → Add deploy key**.
4. Exibe o comando exato de clone:
   ```bash
   git clone git@github-meu-repo:<usuario-ou-org>/<repositorio>.git
   ```

Para gerenciar chaves existentes:
```bash
launchinfra deploy-key ls
launchinfra deploy-key show meu-repo
launchinfra deploy-key rm meu-repo
launchinfra deploy-key empresa --host gitlab.com
```

---

## 9. Modificadores Nginx (`launchinfra mod`)

Ative ou remova recursos sem editar Nginx na mão:

```bash
launchinfra mod meu-site list
launchinfra mod meu-site add gzip
launchinfra mod meu-site add security
launchinfra mod meu-site add cors
launchinfra mod meu-site add protect-hidden
launchinfra mod meu-site add static-cache
launchinfra mod meu-site add spa
launchinfra mod meu-site rm cors
```
