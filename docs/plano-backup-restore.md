# Plano: backup e restore completos (local -> VPS)

Estado: **rascunho para revisão**. Nada disto está implementado.

## 1. Objetivo e decisão

Usar o second-brain localmente e subir para a VPS já com o que ele aprendeu. Decidido: **dump completo do Postgres**, não Brain Pack.

Motivos:
- Um Brain Pack leva só bases de conhecimento e o texto atual dos documentos. Não leva memórias, decisões, tarefas, nem a conta.
- O import de Brain Pack tem um defeito aberto (TODO-012: o worker falha em ~25 ms e a importação fica em "indexing").
- O `DEPLOYMENT.md` já trata o Postgres como uma única fronteira de segurança: conteúdo, artefactos OAuth, chaves de cookie e de assinatura, estado dos jobs, evidência e arquivos de pack vivem juntos.

## 2. O que o dump traz e o que NÃO traz

| Vai no dump | Não vai no dump (tem de ser igual na VPS) |
|---|---|
| Memórias, documentos, chunks e embeddings, decisões, tarefas, objetivos | `SECOND_BRAIN_CONFIG_ENCRYPTION_KEY` (do `.env`) |
| Conta do dono (hash da palavra-passe) | `POSTGRES_PASSWORD` (pode ser diferente: não faz parte dos dados) |
| Chaves de assinatura e de cookie, artefactos OAuth | `OPENROUTER_API_KEY` (uma chave por ambiente, com limite) |
| Configuração guardada na app (encriptada) | `SECOND_BRAIN_PUBLIC_URL` e restantes variáveis do `.env` |

## 3. Condições para o restore funcionar

1. **Mesma chave de encriptação** nos dois lados. Se diferir, a configuração encriptada fica ilegível. `deploy.sh` gera uma chave nova se faltar, por isso na VPS a chave tem de estar no `.env` **antes do primeiro deploy**.
2. **Mesma imagem ou mais nova** que a que gerou o dump, com o histórico de migrações compatível. Restaurar um dump novo num schema antigo falha.
3. **Mesmo modelo de embeddings** (`google/gemini-embedding-001`, 1536 dimensões). Os vetores pertencem ao modelo. Trocar exige re-embedding.
4. **Postgres 18 com pgvector 0.8.2** (a imagem do compose), com `pgcrypto`, `vector` e `btree_gist`.
5. **Origem pública diferente:** tokens e clientes OAuth emitidos para `http://127.0.0.1:8080` não valem em `https://brain.<dom>`. Há que voltar a entrar e reconectar os clientes MCP. A conta e as chaves de assinatura vão no dump, por isso não há novo bootstrap.

## 4. Desenho

### 4.1 `tools/backup.sh`
- `docker compose exec -T postgres pg_dump -Fc` para um ficheiro `second-brain-<UTC>.dump`. Sem `--no-owner` surpresa: o utilizador é o mesmo (`second_brain` na VPS, `second_brain_dev` no dev), por isso o restore usa `--no-owner --no-privileges`.
- Escreve ao lado um `.manifest.json` **sem segredos**: data, tag/digest da imagem, número da última migração, modelo e dimensões de embeddings, contagem de linhas das tabelas principais, SHA-256 do dump.
- Modo `0600`, fora do repositório, e nunca imprime o conteúdo nem as chaves.
- Funciona em dev (`compose.yaml` + `compose.dev.yaml`) e na VPS (`/opt/second-brain`).

### 4.2 `tools/restore.sh`
- Recusa se: SHA-256 não bate, migração do dump é mais nova que a da imagem em execução, modelo ou dimensões de embeddings diferem, ou a base de destino não está vazia (exige `--force-empty-target`).
- Passos: parar `engine`, `admin`, `automation-worker` e `auth`; `pg_restore --clean --if-exists --no-owner --no-privileges` para uma base **nova**; validar contagens contra o manifesto; arrancar de novo.
- Nunca corre sem confirmação interativa quando o destino tem dados.

### 4.3 Transferência
- Local -> VPS por Tailscale (`scp` ou `tailscale file cp`), nunca por canal público. Sem chaves SSH em repositórios.
- O dump contém tudo o que há de sensível: tratar como segredo (disco encriptado, apagar depois, não ir para o GitHub nem para Bitwarden como anexo sem decisão tua).

## 5. Fases

| Fase | O que | Critério de aceitação |
|---|---|---|
| B0 (feito, secção 9) | Ensaio manual local: dump -> instância descartável (volume e porta diferentes) -> restore -> engine `healthy` sem bootstrap -> login com a mesma conta -> pergunta cita um documento antigo | Os dados lidos são iguais aos da origem; nenhum passo exigiu `dev:bootstrap` |
| B1 (feito, PR #12) | `tools/backup.sh` e `tools/restore.sh` com os guardas da secção 4, mais testes (restore com chave errada, imagem antiga, destino com dados, dump corrompido) | Cada guarda recusa com mensagem clara; teste verde em CI |
| B2 | Subida real: chave de encriptação no `.env` da VPS, deploy com base vazia, restore, reconectar clientes | Checklist da secção 6 |
| B3 | Backup diário agendado na VPS (disco local) com retenção 7 diários / 4 semanais / 6 mensais, mais um dump antes de cada deploy com migração nova (guardar os 3 últimos) | Restauro de um backup agendado testado |
| B4 | Cópia encriptada fora da VPS: `restic` para o Backblaze B2 (grátis até 10 GB), só depois de B3 estável | Restauro a partir do B2 testado numa máquina limpa |

B0 pode começar já com comandos manuais; B1 só depois da tua aprovação deste plano.

## 6. Checklist de subida (B2)

- [ ] Chave de encriptação guardada no Bitwarden e escrita no `.env` da VPS antes do primeiro deploy
- [ ] Mesma versão de imagem (ou mais nova) na VPS
- [ ] `OPENROUTER_API_KEY` própria da VPS, com limite de gasto
- [ ] `SECOND_BRAIN_PUBLIC_URL` final definido
- [ ] Dump verificado (SHA-256) e restaurado numa base nova
- [ ] Contagens iguais às do manifesto
- [ ] Login com a conta do dono; reconectar o Claude Code (o cliente de porta fixa tem de ser registado de novo: ver TODO-011)
- [ ] Dump apagado do disco intermédio

## 7. Riscos

| Risco | Mitigação |
|---|---|
| Chave de encriptação perdida ou diferente | Guardar no Bitwarden; guarda no `restore.sh` que compara uma amostra decifrável antes de aceitar |
| Dump com segredos exposto | `0600`, Tailscale, apagar depois |
| Schema da VPS mais antigo que o do dump | Guarda de versão no `restore.sh` |
| Restore a meio deixa a base inconsistente | Restaurar para base nova e só depois trocar; nunca em cima da base viva |
| Kaspersky local interfere com TLS dos contentores (visto em 2026-12-05) | Só afeta o ensaio local, não a VPS |

## 8. Decisões (2026-12-05)

1. **Onde guardar:** primeiro no disco da própria VPS (B3). Depois cópia encriptada no **Backblaze B2** com `restic` (B4), porque o plano grátis cobre isto: 10 GB de armazenamento sempre grátis, chamadas de API grátis, downloads grátis até 3x o armazenado (preços oficiais, conferidos em 2026-12-05; reconferir antes de contratar). Um brain pessoal ocupa megabytes. O `restic` encripta no cliente, e a palavra-passe do repositório vai para o Bitwarden com a chave de encriptação do second-brain. Sem o B4, perder a VPS perde também os backups: enquanto o B4 não existir, fazer uma cópia manual do dump para o PC por Tailscale antes de qualquer operação arriscada.
2. **Retenção:** 7 diários, 4 semanais, 6 mensais (`restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6` no B2; equivalente por script no disco local), mais um dump antes de cada deploy com migração nova (guardar os 3 últimos). Um apagamento de conta só sai dos backups quando a retenção expira (coordenar, como pede o `DEPLOYMENT.md`).
3. **TODO-012 (import de Brain Pack):** fica para depois do B2. Não bloqueia a via do dump. Corrigir logo a seguir, começando por registar a causa real no log do worker.

### Pendente
- Confirmar que o plano grátis do B2 ainda vale no dia em que se criar a conta (política de preços pode mudar).
- Decidir a frequência exata do backup diário (hora) quando se escrever o B3.

## 9. Resultado do B0 (2026-12-05): passou

Ensaio local com uma instância descartável (projeto `sb-b0-test`, porta 8081, Postgres na 55433, volume próprio, mesma imagem e mesma chave de encriptação, origem diferente da de origem).

Comandos usados (base para o `backup.sh` e o `restore.sh`):
1. Dump: `docker exec <pg> pg_dump -U <user> -d <db> -Fc -f /tmp/x.dump`, depois `docker cp` para fora (332 KB, 593 objetos).
2. Destino: subir **só** o `postgres` do projeto novo (base vazia criada pela imagem).
3. Restore: `pg_restore -U <user> -d <db> --no-owner --no-privileges --exit-on-error /tmp/x.dump` (saída 0).
4. Subir o resto (`up -d`): a `migrate` correu sem alterar nada (10 migrações antes e depois) e os 6 serviços ficaram `healthy` **sem `dev:bootstrap`**.

Verificado: contagem de linhas igual em 74 tabelas; hash de contas e de títulos de documentos igual; hash da palavra-passe da conta igual; o issuer OAuth passou a ser a origem nova (`http://127.0.0.1:8081`); o dono entrou com a palavra-passe antiga e viu os 2 documentos.

Aprendido:
- Num segundo stack na mesma máquina é preciso mudar também `SECOND_BRAIN_HTTP_PORT`, `SECOND_BRAIN_OAUTH_PORT` e `SECOND_BRAIN_ADMIN_PORT`, não só a porta do edge e a do Postgres. Na VPS isto não se aplica.
- O job de import falhado (TODO-012) viaja no dump e na cópia esgotou as 5 tentativas (`failed`): confirma que a falha é determinística.
- O restore deve correr com os serviços parados e para uma base nova. Aqui o Postgres arrancou sozinho, sem migrações aplicadas, o que tornou o teste limpo.
- O dump é um segredo: apagado da pasta temporária no fim do ensaio.

Falta para o B1: os guardas da secção 4 (hash, versão de schema, embeddings, destino vazio) e os testes automáticos.
