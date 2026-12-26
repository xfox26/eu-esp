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
```

---

## Bloco 0 — Fundamentos & Estrutura Base
**Status:** `[x]` Concluído (preparação do repo)

- [x] `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.gitignore`, `eu.cfg`, `LICENSE`, `README.md`
- [x] Repositório Git `master` conectado a `https://github.com/xfox26/eu-esp`
- [ ] Criar diretórios: `esp/`, `tools/`, `tests/`, `demo/pages/partials/`, `demo/public/css/`

---

## Bloco 1 — Contexto HTTP, Response, Sessão, App & Utilitários (`esp/http.e`)
**Status:** `[ ]` Pendente  
**Objetivo:** Implementar toda a API de contexto por requisição/thread e funções utilitárias, isolada e testável sem sockets.

### Tarefas
- [ ] Utilitários:
  - `html_escape(s)` (escapa `<`, `>`, `&`, `"`, `'`)
  - `url_encode(s)` e `url_decode(s)` (incluindo `+` → espaço e `%XX`)
- [ ] Estrutura de contexto por requisição/thread (usando índice por `thread_self()` protegido por mutex ou equivalente seguro no `ESP_PROD` e contexto único no subprocesso `ESP_DEV`):
  - Init / reset / teardown explícitos do contexto atual
- [ ] **Request API:** `req_method()`, `req_path()`, `req_query(name, def="")`, `req_form(name, def="")`, `req_param(name, def="")`, `req_header(name, def="")`, `req_cookie(name, def="")`, `req_body()`, `req_ip()`
- [ ] **Response API:** `res_write(data)`, `res_write_escaped(data)`, `res_writeln(data)`, `res_status(code)`, `res_header(name, value)`, `res_cookie(name, val, opts=0)`, `res_redirect(url, code=302)`, `res_json(data, code=200)`, `res_clear()`, `res_end()`
- [ ] **Upload helpers (ligados ao contexto):** `req_has_file(field)`, `req_file(field)` (retorna `map` com `"filename"`, `"content_type"`, `"size"`, `"tmp_path"` ou `0`), `req_files(field)`, `req_file_bytes(file_info)`, `req_file_save(file_info, dest_path)`, `esp_safe_filename(raw_name)` (bloqueia `../`, barras `/`/`\`, NUL e caracteres inválidos)
- [ ] **Estado compartilhado / Sessão:** `session_get(key, def=0)`, `session_set(key, val)`, `session_destroy()`, `app_get(key, def=0)`, `app_set(key, val)`, `app_inc(key, delta=1)` (atômico via `shared_add()`)

### Critério de Teste (`tests/test_http.ex`)
- [ ] `html_escape("<script>'\"&</script>")` neutraliza todos os 5 caracteres
- [ ] `url_encode` / `url_decode` fazem round-trip com espaços, acentos UTF-8 e símbolos
- [ ] `esp_safe_filename("../../etc/passwd")` e caminhos Windows `C:\foo\..\bar` são sanitizados/bloqueados
- [ ] `res_write`, `res_write_escaped`, `res_status`, `res_header`, `res_redirect`, `res_json`, `res_clear`, `res_end` produzem o snapshot de resposta esperado
- [ ] `app_inc` com múltiplas threads concorrentes (`std/thread.e`) soma o total exato sem perda
- [ ] `session_set` / `session_get` / `session_destroy` isolam sessões distintas
- [ ] Execução limpa com `/home/doug/threadEU/source/build-linux-x64/eui tests/test_http.ex`

---

## Bloco 2 — Pré-processador `.esp` e Gerador de Rotas (`esp/compiler.e`)
**Status:** `[ ]` Pendente  
**Objetivo:** Converter páginas `.esp` em módulos `.e` válidos e gerar `routes_gen.e`.

### Tarefas
- [ ] Parser/lexer de tags:
  - `<% codigo %>` → código Euphoria emitido diretamente
  - `<%= expr %>` → `res_write_escaped(expr)`
  - `<%== expr %>` → `res_write(expr)`
  - `<%@ include "caminho/relativo.esp" %>` → inclusão estática em tempo de pré-processamento com **detecção de inclusão circular**
- [ ] Texto HTML fora das tags → `res_write("...")` escapando corretamente `\`, `"`, `\r`, `\n`, `\t`
- [ ] Rastreamento de origem: emitir `-- @esp:<arquivo>:<linha>` no `.e` gerado
- [ ] `esp_transpile_file(esp_path, out_e_path)`
- [ ] `esp_build_project(pages_dir, out_dir)` varrendo `pages/**/*.esp` e gerando `routes_gen.e` com `esp_register_embedded_pages(srv)`

### Critério de Teste (`tests/test_compiler.ex`)
- [ ] Transpila `.esp` contendo `<% %>`, `<%= %>`, `<%== %>`, aspas, barras invertidas e múltiplas linhas
- [ ] Executa o `.e` gerado contra `esp/http.e` e confirma escape XSS em `<%= %>` e saída crua em `<%== %>`
- [ ] Valida `<%@ include %>` simples, aninhado e detecção/erro explícito em inclusão circular (`a.esp` → `b.esp` → `a.esp`)
- [ ] Confirma presença dos comentários `-- @esp:<arquivo>:<linha>`
- [ ] `esp_build_project` gera `routes_gen.e` sintaticamente válido e com as rotas esperadas
- [ ] Execução limpa com `eui tests/test_compiler.ex`

---

## Bloco 3 — Overlay Binário `"ESP1"` (`esp/overlay.e`)
**Status:** `[ ]` Pendente  
**Objetivo:** Empacotar `public/` ao final de um executável e ler em runtime com zero-copy/frozen para threads e suporte a `ETag`.

### Tarefas
- [ ] Formato binário exato (little-endian):
  1. Conteúdo bruto concatenado de todos os arquivos de `public/`
  2. Tabela de índice serializada (`url_path`, `offset` relativo ao início do overlay, `size`, `mime_type`, `etag`)
  3. Rodapé fixo de **16 bytes**:
     - `4 bytes`: `"ESP1"`
     - `8 bytes` LE: `overlay_start_offset`
     - `4 bytes` LE: `index_size`
- [ ] Detector de MIME por extensão (`.html`, `.css`, `.js`, `.json`, `.png`, `.jpg`, `.svg`, `.ico`, `.txt`, `.woff2`, etc.) e cálculo determinístico de `ETag`
- [ ] Funções de empacotamento: anexar `public/` + índice + rodapé em um arquivo alvo (usado por `tools/esp_build.ex` e testes)
- [ ] Funções de runtime:
  - Detectar `"ESP1"` nos últimos 16 bytes de um arquivo (default `command_line()[1]`)
  - Carregar índice em memória
  - Congelar arquivos menores com `shared_freeze()` para leitura *lock-free* entre threads
  - Ler arquivos maiores sob demanda via `seek`
  - Lookup por `url_path` retornando metadados + bytes

### Critério de Teste (`tests/test_overlay.ex`)
- [ ] Cria arquivo stub em `tmp/`, anexa pasta de teste com arquivos texto e binários (incluindo `\0`)
- [ ] Reabre o arquivo, valida magic `"ESP1"`, `overlay_start_offset` e `index_size`
- [ ] Valida round-trip byte-a-byte de cada arquivo, `mime_type` correto e `etag` consistente
- [ ] Testa arquivo acima do limiar de `shared_freeze()` (caminho de leitura sob demanda via `seek`)
- [ ] Testa arquivo sem overlay (retorna ausência limpa sem crash)
- [ ] Execução limpa com `eui tests/test_overlay.ex`

---

## Bloco 4 — Parser `multipart/form-data` (`esp/multipart.e`)
**Status:** `[ ]` Pendente  
**Objetivo:** Parse seguro de formulários multipart com limite de tamanho, arquivos temporários e limpeza automática.

### Tarefas
- [ ] Extração segura de `boundary` do header `Content-Type` (suportando aspas e parâmetros extras)
- [ ] Parsing de partes:
  - Campos de texto (`form_fields`)
  - Arquivos (`filename`, `content_type`, `size`, `tmp_path`) gravados em `upload_tmp_dir` com nome temporário único
  - Suporte a **múltiplos arquivos** no mesmo campo (`req_files(field)`)
- [ ] Aplicação de `esp_safe_filename()` no `filename` original
- [ ] Rejeição segura quando exceder `max_upload_bytes` (sem deixar arquivos parciais órfãos)
- [ ] Helper de cleanup automático ao final da requisição para remover `tmp_path` não movidos via `req_file_save()`

### Critério de Teste (`tests/test_multipart.ex`)
- [ ] Parse de payload com múltiplos campos de texto + 1 arquivo binário (bytes `\0..\255`)
- [ ] Parse de múltiplos arquivos sob o mesmo `name="files"`
- [ ] Rejeição explícita de upload acima de `max_upload_bytes` e ausência de lixo em `tmp/`
- [ ] Sanitização de `filename="../../etc/passwd"`
- [ ] Cleanup remove `tmp_path` não salvo e preserva arquivo já movido com `req_file_save()`
- [ ] Execução limpa com `eui tests/test_multipart.ex`

---

## Bloco 5 — Servidor HTTP/1.1 Multi-thread & Modo `ESP_PROD` (`esp/server.e`)
**Status:** `[ ]` Pendente  
**Objetivo:** Núcleo do servidor HTTP/1.1 com pool de threads nativas, roteamento, middlewares, arquivos estáticos com `ETag`/`304`, isolamento de falhas e graceful shutdown.

### Tarefas
- [ ] Constantes públicas: `ESP_DEV = 1`, `ESP_PROD = 2`
- [ ] `esp_create(map:map config)` com defaults: `port=8080`, `host="127.0.0.1"`, `workers=0` (`thread_cpu_count()`), `mode=ESP_DEV`, `pages_dir`, `static_dir`, `max_body_bytes`, `max_upload_bytes` (10 MB), `upload_tmp_dir="./tmp/uploads"`
- [ ] `esp_route(integer srv, sequence method, sequence path, integer handler_rid)`
- [ ] `esp_static(integer srv, sequence url_prefix, sequence dir_path)`
- [ ] `esp_use(integer srv, integer middleware_rid)`
- [ ] `esp_start(integer srv)` e `esp_stop(integer srv)` (graceful shutdown)
- [ ] Parser HTTP/1.1: request line, querystring, headers (case-insensitive), cookies, `Content-Length`, body `application/x-www-form-urlencoded`, raw body e delegação para `esp/multipart.e`
- [ ] Arquivos estáticos:
  - Prioriza overlay `"ESP1"` se ativo (Bloco 3); caso contrário lê do `static_dir`
  - Proteção contra path traversal (`..`)
  - Headers `Content-Type`, `ETag` e resposta `304 Not Modified` quando `If-None-Match` bate
- [ ] `ESP_PROD`: accept loop na thread principal → canal bufferizado (`chan_create`) → pool de `workers` threads (`std/thread.e`)
- [ ] Isolamento de falhas por requisição usando `std/try.e` (`try_call`/`try_proc` sob `THREAD_CRASH_ISOLATE`), devolvendo HTTP 500 sem derrubar o servidor ou os demais workers
- [ ] Serialização HTTP/1.1 de resposta com `Status`, `Content-Length`, `Set-Cookie`, headers customizados e `Connection: close`

### Critério de Teste (`tests/test_server.ex` ou integração local)
- [ ] GET simples, query string, POST form-urlencoded, POST multipart, headers customizados e cookies
- [ ] Static file retorna MIME correto + `ETag`; segunda requisição com `If-None-Match` retorna `304`
- [ ] Rota que chama `crash("boom")` retorna HTTP `500`, e a próxima requisição em `/` retorna HTTP `200`
- [ ] Requisições concorrentes paralelas incrementam `app_inc` exatamente pelo número enviado
- [ ] `esp_stop(srv)` encerra o loop e os workers de forma limpa

---

## Bloco 6 — Modo `ESP_DEV` com Hot-Reload
**Status:** `[ ]` Pendente  
**Objetivo:** Permitir editar páginas `.esp` e ver a mudança na próxima requisição sem reiniciar o servidor.

### Tarefas
- [ ] Rastrear `mtime` do arquivo `.esp` e de todos os seus `<%@ include %>`
- [ ] Transpilar sob demanda para `.esp_cache/` quando novo ou modificado
- [ ] Gerar/invocar runner temporário via subprocesso isolado `eui`, passando metadados da requisição (incluindo `tmp_path` dos uploads) via pipe/arquivo de contexto
- [ ] Capturar `status`, `headers`, `cookies` e `body` do subprocesso e devolver ao cliente HTTP
- [ ] Reportar erro de sintaxe/runtime do `.esp` como HTTP `500` legível (sem derrubar o servidor principal)

### Critério de Teste
- [ ] Subir servidor em `ESP_DEV`, acessar `/`, editar `index.esp` com o servidor em execução e confirmar via `curl` que a resposta mudou sem reiniciar
- [ ] Editar um partial incluído (`partials/header.esp`) e confirmar invalidação/recompilação automática
- [ ] Introduzir erro proposital em um `.esp`, confirmar HTTP `500`, corrigir e confirmar volta ao HTTP `200`

---

## Bloco 7 — CLI de Empacotamento Único (`tools/esp_build.ex`)
**Status:** `[ ]` Pendente  
**Objetivo:** Gerar um executável único portátil (`ESP_PROD_BUNDLE`) contendo servidor + páginas `.esp` compiladas + estáticos no overlay `"ESP1"`.

### Tarefas
- [ ] Parser de argumentos CLI (diretório do app, `server.ex`, `pages_dir`, `public_dir`, caminho de saída)
- [ ] Passo 1: chamar `esp_build_project(pages_dir, "build_gen")` gerando `.e` + `build_gen/routes_gen.e`
- [ ] Passo 2: invocar `euc -D ESP_PROD_BUNDLE -o <saida> <server.ex>`
- [ ] Passo 3: anexar overlay `"ESP1"` de `public/` ao final do binário `<saida>`
- [ ] Falhar com código de saída != 0 e mensagem clara se qualquer etapa falhar

### Critério de Teste
- [ ] Executar `tools/esp_build.ex` em um app mínimo/demo
- [ ] Verificar que o binário gerado termina com o magic `"ESP1"` nos últimos 16 bytes
- [ ] Verificar execução limpa de `euc` sem warnings bloqueantes

---

## Bloco 8 — Aplicação Demonstrativa (`demo/`)
**Status:** `[ ]` Pendente  
**Objetivo:** App completo exercitando todos os recursos em `ESP_DEV` e `ESP_PROD_BUNDLE`.

### Tarefas
- [ ] `demo/server.ex` (compatível com `ESP_DEV`, `ESP_PROD` e `ESP_PROD_BUNDLE` via `ifdef ESP_PROD_BUNDLE`)
- [ ] `demo/pages/partials/header.esp` e `demo/pages/partials/footer.esp`
- [ ] `demo/pages/index.esp` (querystring `?nome=<script>` escapado, contador atômico `app_inc`, sessão, links)
- [ ] `demo/pages/upload.esp` (formulário + handler `multipart/form-data` salvando em `./uploads/` com `esp_safe_filename`)
- [ ] `demo/pages/crash_test.esp` (rota `/crash` chamando `crash()` para provar isolamento)
- [ ] `demo/public/css/style.css`

### Critério de Teste
- [ ] `demo/server.ex` sobe em `ESP_DEV` sem erros e responde em todas as rotas

---

## Bloco 9 — Validação Final Obrigatória (Critérios de `prompt_inicial.md`)
**Status:** `[ ]` Pendente  
**Objetivo:** Executar e registrar resultados reais de todas as validações antes de concluir a v1.

### 1. Suíte de Testes Unitários (`eutest` / `eui`)
- [ ] `tests/test_http.ex` PASS
- [ ] `tests/test_compiler.ex` PASS
- [ ] `tests/test_overlay.ex` PASS
- [ ] `tests/test_multipart.ex` PASS
- [ ] `tests/test_server.ex` PASS

### 2. Integração em `ESP_DEV`
- [ ] `GET /` → HTTP `200`
- [ ] `GET /?nome=<script>` → HTML escapado (`&lt;script&gt;`, sem XSS)
- [ ] `POST /upload` (multipart) → arquivo salvo com nome seguro
- [ ] `GET /css/style.css` → MIME `text/css` + `ETag`
- [ ] Edição ao vivo de `demo/pages/index.esp` → próximo `curl` reflete a mudança sem reiniciar

### 3. Executável Único Portátil em Diretório Isolado (`/tmp/esp_isolated_test`)
- [ ] Gerar binário com `tools/esp_build.ex` no `demo/`
- [ ] Copiar **apenas o binário** para `/tmp/esp_isolated_test` (sem `pages/` e sem `public/`)
- [ ] `GET /` → HTTP `200` + `app_inc` incrementando corretamente sob requisições concorrentes paralelas
- [ ] `GET /css/style.css` → servido do overlay `"ESP1"` + `304 Not Modified` ao enviar `If-None-Match`
- [ ] `POST /upload` → multipart gravando em `./uploads/`
- [ ] `GET /crash` → HTTP `500` seguido de `GET /` → HTTP `200`
- [ ] Limpeza de diretórios temporários (`/tmp/esp_isolated_test`, `.esp_cache/`, `build_gen/`, `tmp/`) e `git status` limpo
