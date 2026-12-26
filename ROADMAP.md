# Roadmap de Implementação — `eu-esp` (Euphoria Server Pages) v1

Controle de execução baseado em [prompt_inicial.md](prompt_inicial.md), dividido em **blocos incrementais e testáveis**.

> **Regras transversais (ver [AGENTS.md](AGENTS.md)):**
> - Toolchain: `/home/doug/threadEU/source/build-linux-x64/{eui,euc,eutest}` (**não** usar `/home/doug/.local/bin/eui` v4.1.0).
> - API única e direta (sem padrão em 2 camadas).
> - Chamadas a funções sem usar o retorno são diretas (sem `{} = func(...)` ou `_ = func(...)`).
> - Dependências restritas à stdlib do `threaded_euphoria` (`std/thread.e`, `std/try.e`, `std/socket.e`, etc.).
> - Portabilidade Linux e Windows (separadores de caminho, sockets e quebras de linha).

---

## Grafo de Dependências dos Blocos

```mermaid
flowchart TD
    B0["Bloco 0: Fundamentos & Estrutura Base"] --> B1["Bloco 1: Contexto HTTP & Utilitários (esp/http.e)"]
    B0 --> B2["Bloco 2: Pré-processador .esp (esp/compiler.e)"]
    B0 --> B3["Bloco 3: Overlay Binário ESP1 (esp/overlay.e)"]
    B1 --> B4["Bloco 4: Parser multipart/form-data (esp/multipart.e)"]
    B1 --> B5["Bloco 5: Servidor HTTP/1.1 & ESP_PROD (esp/server.e)"]
    B3 --> B5
    B4 --> B5
    B2 --> B6["Bloco 6: Modo ESP_DEV com Hot-Reload"]
    B5 --> B6
    B2 --> B7["Bloco 7: CLI de Build (tools/esp_build.ex)"]
    B3 --> B7
    B5 --> B7
    B6 --> B8["Bloco 8: Demo Completa (demo/)"]
    B7 --> B8
    B8 --> B9["Bloco 9: Validação Final Ponta a Ponta"]
    B9 --> B10["Bloco 10: Suíte de Bugs, Edge Cases & Benchmark"]
```

---

## Bloco 0 — Fundamentos & Estrutura Base
**Status:** `[x]` Concluído

- [x] `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.gitignore`, `eu.cfg`, `LICENSE`, `README.md`
- [x] Repositório Git `master` conectado a `https://github.com/xfox26/eu-esp`
- [x] Criar diretórios: `esp/`, `tools/`, `tests/`, `demo/pages/partials/`, `demo/public/css/`

---

## Bloco 1 — Contexto HTTP, Response, Sessão, App & Utilitários (`esp/http.e`)
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Implementar toda a API de contexto por requisição/thread e funções utilitárias, isolada e testável sem sockets.

### Tarefas
- [x] Utilitários:
  - `html_escape(s)` (escapa `<`, `>`, `&`, `"`, `'`)
  - `url_encode(s)` e `url_decode(s)` (incluindo `+` → espaço e `%XX`)
- [x] Estrutura de contexto por requisição/thread (usando snapshot isolado por worker thread do `threaded_euphoria` + contexto único no subprocesso `ESP_DEV`):
  - Init / reset / teardown explícitos do contexto atual
- [x] **Request API:** `req_method()`, `req_path()`, `req_query(name, def="")`, `req_form(name, def="")`, `req_param(name, def="")`, `req_header(name, def="")`, `req_cookie(name, def="")`, `req_body()`, `req_ip()`
- [x] **Response API:** `res_write(data)`, `res_write_escaped(data)`, `res_writeln(data)`, `res_status(code)`, `res_header(name, value)`, `res_cookie(name, val, opts=0)`, `res_redirect(url, code=302)`, `res_json(data, code=200)`, `res_clear()`, `res_end()`
- [x] **Upload helpers (ligados ao contexto):** `req_has_file(field)`, `req_file(field)` (retorna `map` com `"filename"`, `"content_type"`, `"size"`, `"tmp_path"` ou `0`), `req_files(field)`, `req_file_bytes(file_info)`, `req_file_save(file_info, dest_path)`, `esp_safe_filename(raw_name)` (bloqueia `../`, barras `/`/`\`, NUL e caracteres inválidos)
- [x] **Estado compartilhado / Sessão:** `session_get(key, def=0)`, `session_set(key, val)`, `session_destroy()`, `app_get(key, def=0)`, `app_set(key, val)`, `app_inc(key, delta=1)` (atômico via `shared_add()`)

### Critério de Teste (`tests/test_http.ex`)
- [x] `html_escape("<script>'\"&</script>")` neutraliza todos os 5 caracteres
- [x] `url_encode` / `url_decode` fazem round-trip com espaços, acentos UTF-8 e símbolos
- [x] `esp_safe_filename("../../etc/passwd")` e caminhos Windows `C:\foo\..\bar` são sanitizados/bloqueados
- [x] `res_write`, `res_write_escaped`, `res_status`, `res_header`, `res_redirect`, `res_json`, `res_clear`, `res_end` produzem o snapshot de resposta esperado
- [x] `app_inc` com múltiplas threads concorrentes (`std/thread.e`) soma o total exato sem perda
- [x] `session_set` / `session_get` / `session_destroy` isolam sessões distintas
- [x] Execução limpa com `/home/doug/threadEU/source/build-linux-x64/eui` (`eutest`) e `euc` release

---

## Bloco 2 — Pré-processador `.esp` e Gerador de Rotas (`esp/compiler.e`)
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Converter páginas `.esp` em módulos `.e` válidos e gerar `routes_gen.e`.

### Tarefas
- [x] Parser/lexer de tags:
  - `<% codigo %>` → código Euphoria emitido diretamente
  - `<%= expr %>` → `res_write_escaped(expr)`
  - `<%== expr %>` → `res_write(expr)`
  - `<%@ include "caminho/relativo.esp" %>` → inclusão estática em tempo de pré-processamento com **detecção de inclusão circular**
- [x] Texto HTML fora das tags → `res_write("...")` escapando corretamente `\`, `"`, `\r`, `\n`, `\t`, `\0`
- [x] Rastreamento de origem: emitir `-- @esp:<arquivo>:<linha>` no `.e` gerado
- [x] `esp_transpile_file(esp_path, out_e_path)`
- [x] `esp_build_project(pages_dir, out_dir)` varrendo `pages/**/*.esp` e gerando `routes_gen.e` com `esp_register_embedded_pages(srv)`

### Critério de Teste (`tests/test_compiler.ex`)
- [x] Transpila `.esp` contendo `<% %>`, `<%= %>`, `<%== %>`, aspas, barras invertidas e múltiplas linhas
- [x] Executa o `.e` gerado contra `esp/http.e` e confirma escape XSS em `<%= %>` e saída crua em `<%== %>`
- [x] Valida `<%@ include %>` simples, aninhado e detecção/erro explícito em inclusão circular (`a.esp` → `b.esp` → `a.esp`)
- [x] Confirma presença dos comentários `-- @esp:<arquivo>:<linha>`
- [x] `esp_build_project` gera `routes_gen.e` sintaticamente válido e com as rotas esperadas
- [x] Execução limpa com `eui` (`eutest`) e `euc` release

---

## Bloco 3 — Overlay Binário `"ESP1"` (`esp/overlay.e`)
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Empacotar `public/` ao final de um executável e ler em runtime com zero-copy/frozen para threads e suporte a `ETag`.

### Tarefas
- [x] Formato binário exato (little-endian):
  1. Conteúdo bruto concatenado de todos os arquivos de `public/`
  2. Tabela de índice serializada (`url_path`, `offset` relativo ao início do overlay, `size`, `mime_type`, `etag`)
  3. Rodapé fixo de **16 bytes**:
     - `4 bytes`: `"ESP1"`
     - `8 bytes` LE: `overlay_start_offset`
     - `4 bytes` LE: `index_size`
- [x] Detector de MIME por extensão (`.html`, `.css`, `.js`, `.json`, `.png`, `.jpg`, `.svg`, `.ico`, `.txt`, `.woff2`, etc.) e cálculo determinístico de `ETag`
- [x] Funções de empacotamento: anexar `public/` + índice + rodapé em um arquivo alvo (usado por `tools/esp_build.ex` e testes)
- [x] Funções de runtime:
  - Detectar `"ESP1"` nos últimos 16 bytes de um arquivo (default `command_line()[1]`)
  - Carregar índice em memória
  - Congelar arquivos menores com `shared_freeze()` para leitura *lock-free* entre threads
  - Ler arquivos maiores sob demanda via `seek`
  - Lookup por `url_path` retornando metadados + bytes

### Critério de Teste (`tests/test_overlay.ex`)
- [x] Cria arquivo stub em `tmp/`, anexa pasta de teste com arquivos texto e binários (incluindo `\0`)
- [x] Reabre o arquivo, valida magic `"ESP1"`, `overlay_start_offset` e `index_size`
- [x] Valida round-trip byte-a-byte de cada arquivo, `mime_type` correto e `etag` consistente
- [x] Testa arquivo acima do limiar de `shared_freeze()` (caminho de leitura sob demanda via `seek`)
- [x] Testa arquivo sem overlay e rodapé corrompido (retorna ausência limpa sem crash)
- [x] Execução limpa com `eui` (`eutest`) e `euc` release

---

## Bloco 4 — Parser `multipart/form-data` (`esp/multipart.e`)
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Parse seguro de formulários multipart com limite de tamanho, arquivos temporários e limpeza automática.

### Tarefas
- [x] Extração segura de `boundary` do header `Content-Type` (suportando aspas e parâmetros extras)
- [x] Parsing de partes:
  - Campos de texto (`form_fields`)
  - Arquivos (`filename`, `content_type`, `size`, `tmp_path`) gravados em `upload_tmp_dir` com nome temporário único
  - Suporte a **múltiplos arquivos** no mesmo campo (`req_files(field)`)
- [x] Aplicação de `esp_safe_filename()` no `filename` original
- [x] Rejeição segura quando exceder `max_upload_bytes` (sem deixar arquivos parciais órfãos)
- [x] Helper de cleanup automático ao final da requisição para remover `tmp_path` não movidos via `req_file_save()`

### Critério de Teste (`tests/test_multipart.ex`)
- [x] Parse de payload com múltiplos campos de texto + 1 arquivo binário (bytes `\0..\255`)
- [x] Parse de múltiplos arquivos sob o mesmo `name="files"`
- [x] Rejeição explícita de upload acima de `max_upload_bytes` e ausência de lixo em `tmp/`
- [x] Sanitização de `filename="../../etc/passwd"`
- [x] Cleanup remove `tmp_path` não salvo e preserva arquivo já movido com `req_file_save()`
- [x] Execução limpa com `eui` (`eutest`) e `euc` release

---

## Bloco 5 — Servidor HTTP/1.1 Multi-thread & Modo `ESP_PROD` (`esp/server.e`)
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Núcleo do servidor HTTP/1.1 com pool de threads nativas, roteamento, middlewares, arquivos estáticos com `ETag`/`304`, isolamento de falhas e graceful shutdown.

### Tarefas
- [x] Constantes públicas: `ESP_DEV = 1`, `ESP_PROD = 2`
- [x] `esp_create(map:map config)` com defaults: `port=8080`, `host="127.0.0.1"`, `workers=0` (`thread_cpu_count()`), `mode=ESP_DEV`, `pages_dir`, `static_dir`, `max_body_bytes`, `max_upload_bytes` (10 MB), `upload_tmp_dir="./tmp/uploads"`
- [x] `esp_route(integer srv, sequence method, sequence path, integer handler_rid)` (suporta `"*"` e `:param`)
- [x] `esp_static(integer srv, sequence url_prefix, sequence dir_path)`
- [x] `esp_use(integer srv, integer middleware_rid)`
- [x] `esp_start(integer srv)` e `esp_stop(integer srv)` (graceful shutdown)
- [x] Parser HTTP/1.1: request line, querystring, headers (case-insensitive), cookies, `Content-Length`, body `application/x-www-form-urlencoded`, raw body e delegação para `esp/multipart.e`
- [x] Arquivos estáticos:
  - Prioriza overlay `"ESP1"` se ativo (Bloco 3); caso contrário lê do `static_dir`
  - Proteção contra path traversal (`..`, `%2e%2e`, NUL, canonical path check)
  - Headers `Content-Type`, `ETag` e resposta `304 Not Modified` quando `If-None-Match` bate
- [x] `ESP_PROD`: accept loop na thread principal → canal bufferizado (`chan_create`) → pool de `workers` threads (`std/thread.e`)
- [x] Isolamento de falhas por requisição usando `std/try.e` (`try_call` sob `THREAD_CRASH_ISOLATE`), devolvendo HTTP 500 sem derrubar o servidor ou os demais workers
- [x] Serialização HTTP/1.1 de resposta com `Status`, `Content-Length`, `Set-Cookie`, headers customizados e `Connection: close`

### Critério de Teste (`tests/test_server.ex`)
- [x] GET simples, query string, POST form-urlencoded, POST multipart, headers customizados e `:param` JSON
- [x] Static file retorna MIME correto + `ETag`; segunda requisição com `If-None-Match` retorna `304`
- [x] Rota que chama `crash("boom")` retorna HTTP `500` (descartando output parcial), e a próxima requisição retorna HTTP `200`
- [x] Requisições concorrentes paralelas incrementam `app_inc` exatamente pelo número enviado
- [x] `esp_stop(srv)` encerra o loop e os workers de forma limpa
- [x] Execução limpa sob `eutest` (`eui`) e `euc` release

---

## Bloco 6 — Modo `ESP_DEV` com Hot-Reload
**Status:** `[x]` Concluído (`eutest` + `euc` 100% PASS)
**Objetivo:** Permitir editar páginas `.esp` e ver a mudança na próxima requisição sem reiniciar o servidor.

### Tarefas
- [x] Rastrear `mtime`, tamanho e hash de conteúdo do arquivo `.esp` e de todos os seus `<%@ include %>`
- [x] Transpilar sob demanda para `.esp_cache/` quando novo ou modificado
- [x] Gerar/invocar runner temporário via subprocesso isolado `eui`, passando metadados da requisição (incluindo `tmp_path` dos uploads, sessão e snapshot `app_*`) via arquivo serializado
- [x] Capturar `status`, `headers`, `cookies`, `body` e sync de sessão/app via `stdout` (`__ESP_DEV_RES__:`) e devolver ao cliente HTTP
- [x] Reportar erro de sintaxe/runtime do `.esp` como HTTP `500` legível (sem derrubar o servidor principal)

### Critério de Teste (`tests/test_server.ex`)
- [x] Subir servidor em `ESP_DEV`, acessar `/`, editar `index.esp` com o servidor em execução e confirmar que a resposta mudou sem reiniciar
- [x] Editar um partial incluído (`partials/header.esp`) e confirmar invalidação/recompilação automática
- [x] Introduzir erro proposital em um `.esp`, confirmar HTTP `500`, corrigir e confirmar volta ao HTTP `200`

---

## Bloco 7 — CLI de Empacotamento Único (`tools/esp_build.ex`)
**Status:** `[x]` Concluído
**Objetivo:** Gerar um executável único portátil (`ESP_PROD_BUNDLE`) contendo servidor + páginas `.esp` compiladas + estáticos no overlay `"ESP1"`.

### Tarefas
- [x] Parser de argumentos CLI (diretório do app, `server.ex`, `pages_dir`, `public_dir`, caminho de saída)
- [x] Passo 1: chamar `esp_build_project(pages_dir, "build_gen")` gerando `.e` + `build_gen/routes_gen.e`
- [x] Passo 2: invocar `euc -D ESP_PROD_BUNDLE -o <saida> <server.ex>`
- [x] Passo 3: anexar overlay `"ESP1"` de `public/` ao final do binário `<saida>`
- [x] Falhar com código de saída != 0 e mensagem clara se qualquer etapa falhar

### Critério de Teste
- [x] Executar `tools/esp_build.ex` no `demo/` (`tmp/demo_esp`, 952.934 bytes, 1 asset)
- [x] Verificar que o binário gerado termina com o magic `"ESP1"` nos últimos 16 bytes
- [x] Verificar execução limpa de `euc` sem warnings bloqueantes

---

## Bloco 8 — Aplicação Demonstrativa (`demo/`)
**Status:** `[x]` Concluído
**Objetivo:** App completo exercitando todos os recursos em `ESP_DEV` e `ESP_PROD_BUNDLE`.

### Tarefas
- [x] `demo/server.ex` (compatível com `ESP_DEV`, `ESP_PROD` e `ESP_PROD_BUNDLE` via `ifdef ESP_PROD_BUNDLE`)
- [x] `demo/pages/partials/header.esp` e `demo/pages/partials/footer.esp`
- [x] `demo/pages/index.esp` (querystring `?nome=<script>` escapado, contador atômico `app_inc`, sessão, links)
- [x] `demo/pages/upload.esp` (formulário + handler `multipart/form-data` salvando em `./uploads/` com `esp_safe_filename`)
- [x] `demo/pages/crash_test.esp` (rota `/crash` chamando `crash()` para provar isolamento)
- [x] `demo/public/css/style.css`

### Critério de Teste
- [x] `demo/server.ex` sobe em `ESP_DEV` sem erros e responde em todas as rotas (`/`, `/?nome=<script>`, `/upload`, `/css/style.css`, `/crash` → `500` → `/` → `200`)

---

## Bloco 9 — Validação Final Obrigatória (Critérios de `prompt_inicial.md`)
**Status:** `[x]` Concluído (100% PASS + docs revisadas)
**Objetivo:** Executar e registrar resultados reais de todas as validações antes de concluir a v1.

### 1. Suíte de Testes Unitários (`eutest` / `eui`)
- [x] `tests/test_http.ex` PASS
- [x] `tests/test_compiler.ex` PASS
- [x] `tests/test_overlay.ex` PASS
- [x] `tests/test_multipart.ex` PASS
- [x] `tests/test_server.ex` PASS

### 2. Integração em `ESP_DEV`
- [x] `GET /` → HTTP `200`
- [x] `GET /?nome=<script>` → HTML escapado (`Olá, &lt;script&gt;alert(1)&lt;/script&gt;!`, sem XSS)
- [x] `POST /upload` (multipart) → HTTP `200`, arquivo salvo com nome seguro (`uploads/dev_safe.txt`)
- [x] `GET /css/style.css` → HTTP `200`, MIME `text/css; charset=utf-8` + `ETag`
- [x] Edição ao vivo de `demo/pages/index.esp` → próximo `curl` reflete a mudança sem reiniciar (`HOT_RELOAD_VERIFIED_LIVE`)

### 3. Executável Único Portátil em Diretório Isolado (`/tmp/esp_isolated_test`)
- [x] Gerar binário com `tools/esp_build.ex` no `demo/` (`tmp/demo_esp`, 952.934 bytes, 1 asset)
- [x] Copiar **apenas o binário** para `/tmp/esp_isolated_test` (sem `pages/` e sem `public/`)
- [x] `GET /` → 20/20 HTTP `200` paralelos + `app_inc` exato (`visits=21` na requisição seguinte)
- [x] `GET /css/style.css` → servido do overlay `"ESP1"` (`200`, `text/css`, `ETag`) + `304 Not Modified` ao enviar `If-None-Match`
- [x] `POST /upload` → HTTP `200`, multipart gravando em `./uploads/iso_saved.txt`
- [x] `GET /crash` → HTTP `500` seguido de `GET /` → HTTP `200` (`visits=22`)
- [x] Revisão de docstrings `--**` (`esp/*.e`), geração de `docs/API.md` (77 rotinas, 4 constantes), `docs/README.md` e atualização de `README.md`
- [x] Limpeza de diretórios temporários (`/tmp/esp_isolated_test`, `.esp_cache/`, `build_gen/`, `tmp/`, `uploads/`) e `git status` limpo

---

## Bloco 10 — Suíte de Testes, Validações e Benchmark (Bugs, Edge Cases & Performance)
**Status:** `[ ]` Pendente  
**Objetivo:** Investigar proativamente bugs ocultos, casos de borda de protocolo/segurança/concorrência e gargalos ou regressões de performance antes de congelar a v1.

### 1. Casos de Borda & Caça a Bugs (`tests/test_edge_cases.ex`)
- [ ] **HTTP/1.1 & Parsing:**
  - Request lines malformadas, métodos inválidos, URLs muito longas, headers duplicados / case-insensitive / vazios / com `:` no valor
  - `Content-Length` ausente, inválido, `0`, ou maior que `max_body_bytes` (rejeição limpa com HTTP `413` / `400`)
  - Payloads truncados e desconexão abrupta do cliente no meio do envio/recebimento
  - Path traversal em rotas e arquivos estáticos (`/../../etc/passwd`, `%2e%2e%2f`, barras invertidas `\`, NUL bytes `%00`)
  - Querystrings/forms com chaves repetidas, valores vazios, UTF-8 multibyte e `%XX` inválido
- [ ] **Pré-processador `.esp`:**
  - Arquivo vazio, apenas HTML, apenas código `<% %>`, tags não fechadas, `<%` / `%>` dentro de strings ou comentários Euphoria
  - Includes circulares diretos (`a -> a`) e indiretos (`a -> b -> c -> a`), include inexistente e include fora do `pages_dir`
  - Strings HTML com aspas simples, duplas, barras invertidas, `\r\n`, UTF-8 e sequências de escape
- [ ] **Multipart & Uploads:**
  - Boundary ausente, malformado, com aspas e com tamanho no limite exato
  - Corpo exatamente igual a `max_upload_bytes` (aceita) vs `max_upload_bytes + 1` (rejeita sem deixar órfãos em `tmp/`)
  - Arquivo de 0 bytes, filename vazio, filename só com `../`, colisão de nomes temporários sob upload concorrente
  - Garantia de limpeza de `tmp_path` mesmo quando a rota dá `crash()`
- [ ] **Overlay `"ESP1"`:**
  - Pasta `public/` vazia, arquivos de 0 bytes, arquivos binários grandes (acima do limiar `shared_freeze()`), caracteres especiais em caminhos
  - Arquivo corrompido / magic inválido / `index_size` inconsistente / `overlay_start_offset` fora do arquivo (falha graciosa sem crash)
- [ ] **Concorrência, Sessão & Isolamento:**
  - Tempestade de requisições misturando `GET /`, `POST /upload`, `GET /css/style.css` e `GET /crash` simultâneos
  - Corrida na criação inicial de chaves de `app_inc` e `session_set` sob muitas threads
  - Verificação de vazamento de contexto entre requisições consecutivas no mesmo worker (headers, cookies, status, body, uploads e `res_end`)
  - Verificação de vazamento de memória/arquivos temporários e FDs abertos após milhares de requisições

### 2. Benchmarks & Análise de Performance (`benchmarks/bench_esp.ex`)
- [ ] **Micro-benchmarks:**
  - `html_escape`, `url_encode`/`url_decode` e `esp_safe_filename` (MB/s e ops/s com payloads pequenos e grandes)
  - Transpilação `.esp` → `.e` (`esp_transpile_file` em templates pequenos e com múltiplos includes)
  - Parser `multipart/form-data` com arquivos de 1 KB, 100 KB e 1 MB
  - Leitura de estáticos no overlay `"ESP1"`: `shared_freeze()` vs `seek` sob demanda
- [ ] **Benchmarks de servidor (`ESP_PROD` compilado com `euc`):**
  - Throughput (req/s) e latência (`p50`, `p95`, `p99`) com concorrência `1`, `4`, `8`, `16` e `32` clientes
  - Comparação entre `workers = 1`, `workers = 2`, `workers = 4` e `workers = thread_cpu_count()`
  - Rotas medidas: texto estático curto, página `.esp` dinâmica, `app_inc` sob alta contenção, estático no overlay (`200` e `304`), e rota sob `try_call`/`try_proc` (medindo o overhead de criar thread por requisição vs worker pool!)
- [ ] **Relatório de achados:**
  - Documentar em `benchmarks/RESULTS.md` (hardware, flags, números reais, gargalos identificados e correções aplicadas ou planejadas para v1.1)
  - Garantir que qualquer bug descoberto ganhe um teste de regressão na suíte em `tests/`
