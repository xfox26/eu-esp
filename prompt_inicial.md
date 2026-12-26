# Tarefa: Criar a biblioteca ESP (Euphoria Server Pages) v1 para Threaded Euphoria

## Visão Geral e Objetivo
Criar um novo projeto/biblioteca chamado **ESP (Euphoria Server Pages)** para o ecossistema `threaded_euphoria` (compatível com Linux e Windows), oferecendo um servidor HTTP/1.1 multi-thread com páginas dinâmicas `.esp` inspiradas no ASP Clássico, suporte a upload de arquivos e empacotamento em **executável único portátil** (servidor + páginas `.esp` compiladas + estáticos CSS/JS/imagens via **overlay binário** anexado ao final do executável).

---

## Arquitetura e Estrutura do Projeto

Organize o repositório de forma limpa:
- `esp/server.e` — Servidor HTTP/1.1 multi-thread (accept loop + canal bufferizado + pool de threads OS nativas via `std/thread.e`), roteamento, middlewares, arquivos estáticos com MIME/ETag (`304 Not Modified`), isolamento de falhas por requisição (`THREAD_CRASH_ISOLATE` / `std/try.e` retornando HTTP 500 sem derrubar o servidor) e graceful shutdown.
- `esp/http.e` — API pública usada dentro das páginas `.esp` e handlers (`req_*`, `res_*`, `session_*`, `app_*`, `req_file*`, `html_escape`, `url_encode`, `url_decode`), com contexto isolado por thread/requisição.
- `esp/multipart.e` — Parser seguro de `multipart/form-data` com limite configurável (`max_upload_bytes`), gravando arquivos recebidos em `upload_tmp_dir` com limpeza automática ao fim da requisição caso não sejam movidos.
- `esp/compiler.e` — Pré-processador `.esp` → `.e` e gerador de `routes_gen.e`.
- `esp/overlay.e` — Empacotador e leitor de overlay binário (`"ESP1"`) anexado ao final do executável gerado pelo `euc`.
- `tools/esp_build.ex` — CLI de build para gerar o executável único portátil (`ESP_PROD_BUNDLE`).
- `demo/` — Aplicação demonstrativa completa (`server.ex`, `pages/index.esp`, `pages/upload.esp`, `pages/crash_test.esp`, `pages/partials/header.esp`, `pages/partials/footer.esp`, `public/css/style.css`).
- `tests/` — Testes unitários e de integração automatizados.

---

## Requisitos Técnicos Detalhados

### 1. Sintaxe do Pré-processador `.esp` (`esp/compiler.e`)
- `<% codigo %>` — código Euphoria puro emitido diretamente.
- `<%= expr %>` — converte `expr` para string e chama `res_write_escaped(...)` (escape HTML automático contra XSS: `<`, `>`, `&`, `"`, `'`).
- `<%== expr %>` — saída HTML crua via `res_write(...)` sem escape.
- `<%@ include "caminho/relativo.esp" %>` — inclusão estática em tempo de pré-processamento (com detecção de inclusão circular).
- Todo texto HTML fora das tags vira chamadas `res_write(...)` escapando corretamente aspas, barras invertidas e quebras de linha em literais Euphoria.
- Preserve o rastreamento de linhas emitindo comentários `-- @esp:<arquivo>:<linha>` no `.e` gerado para facilitar debug.
- `esp_transpile_file(esp_path, out_e_path)` e `esp_build_project(pages_dir, out_dir)` gerando `routes_gen.e` com `esp_register_embedded_pages(srv)`.

### 2. API Pública (`esp/server.e` e `esp/http.e`)
Implemente exatamente a superfície abaixo (compatível com `ESP_DEV` e `ESP_PROD` sem alterar uma linha nos `.esp`):

**Servidor (`esp/server.e`):**
- Constantes: `ESP_DEV = 1`, `ESP_PROD = 2`.
- `esp_create(map:map config)` — aceita: `port` (padrão `8080`), `host` (`"127.0.0.1"`), `workers` (`0` = `thread_cpu_count()`), `mode` (`ESP_DEV` ou `ESP_PROD`), `pages_dir`, `static_dir`, `max_body_bytes`, `max_upload_bytes` (padrão 10 MB), `upload_tmp_dir` (padrão `"./tmp/uploads"`).
- `esp_route(integer srv, sequence method, sequence path, integer handler_rid)`
- `esp_static(integer srv, sequence url_prefix, sequence dir_path)`
- `esp_use(integer srv, integer middleware_rid)`
- `esp_start(integer srv)` e `esp_stop(integer srv)`

**Contexto por Requisição (`esp/http.e`):**
- **Request:** `req_method()`, `req_path()`, `req_query(name, def="")`, `req_form(name, def="")`, `req_param(name, def="")`, `req_header(name, def="")`, `req_cookie(name, def="")`, `req_body()`, `req_ip()`.
- **Upload:** `req_has_file(field)`, `req_file(field)` (retorna `map` com `"filename"`, `"content_type"`, `"size"`, `"tmp_path"` ou `0`), `req_files(field)`, `req_file_bytes(file_info)`, `req_file_save(file_info, dest_path)`, `esp_safe_filename(raw_name)` (bloqueia `../`, barras e caracteres inválidos).
- **Response:** `res_write(data)`, `res_write_escaped(data)`, `res_writeln(data)`, `res_status(code)`, `res_header(name, value)`, `res_cookie(name, val, opts=0)`, `res_redirect(url, code=302)`, `res_json(data, code=200)`, `res_clear()`, `res_end()`.
- **Estado compartilhado / Sessão:** `session_get(key, def=0)`, `session_set(key, val)`, `session_destroy()`, `app_get(key, def=0)`, `app_set(key, val)`, `app_inc(key, delta=1)` (atômico via `shared_add()`).
- **Utilitários:** `html_escape(s)`, `url_encode(s)`, `url_decode(s)`.

### 3. Dois Modos de Execução (`ESP_DEV` vs `ESP_PROD`)
- **Modo `ESP_DEV` (Hot-Reload via subprocesso isolado):**
  - Ao receber requisição para uma página `.esp`, verifica o `mtime` do arquivo (e de seus includes). Se mudou ou não foi transpilado ainda, transpila para uma pasta de cache temporária (`.esp_cache/`).
  - O servidor principal faz o parse do HTTP e de eventual `multipart/form-data` (salvando uploads em `upload_tmp_dir`), passa os metadados da requisição (incluindo `tmp_path` dos uploads) para um processo isolado `eui` via pipe/arquivo de contexto e captura o resultado (`status`, `headers`, `body`) via `stdout`, devolvendo ao cliente.
  - Assim o desenvolvedor edita o `.esp`, dá F5 e vê a mudança na hora sem reiniciar o servidor.
- **Modo `ESP_PROD` (In-process com Threads Nativas):**
  - Thread principal faz `accept()` nos sockets TCP e envia os handles por um canal bufferizado (`chan_create`).
  - Pool de `workers` threads reais (`std/thread.e`) consome do canal e executa `call_func(page_rid, {})` dentro do mesmo processo com contexto isolado por thread.
  - Qualquer falha fatal numa rota é capturada por isolamento de erro, devolvendo HTTP 500 sem derrubar o servidor.

### 4. Executável Único Portátil com Overlay Binário (`esp/overlay.e` + `tools/esp_build.ex`)
Implemente o empacotamento por **overlay anexado ao final do executável** (Opção B):
- **Formato do bloco anexado ao final do binário compilado (`euc`):**
  1. Conteúdo bruto concatenado de todos os arquivos de `public/`.
  2. Tabela de índice serializada contendo, para cada arquivo: `url_path` (ex.: `"/css/style.css"`), `offset` (relativo ao início do bloco de overlay), `size`, `mime_type` e `etag` (hash pré-calculado).
  3. Rodapé fixo de **16 bytes** no final exato do executável:
     - 4 bytes magic: `"ESP1"`
     - 8 bytes little-endian: `overlay_start_offset` (posição no arquivo onde o bloco de overlay começa)
     - 4 bytes little-endian: `index_size` (tamanho da tabela de índice logo antes dos 16 bytes finais)
- **Fluxo do CLI `tools/esp_build.ex`:**
  1. Transpila `pages/**/*.esp` para `build_gen/` e gera `build_gen/routes_gen.e`.
  2. Invoca `euc -D ESP_PROD_BUNDLE -o <saida> <server.ex>`.
  3. Anexa o bloco de overlay de `public/` + índice + rodapé `"ESP1"` ao final do binário `<saida>`.
- **Leitura em tempo de execução (`esp/overlay.e`):**
  - No `esp_start()`, se compilado com `ESP_PROD_BUNDLE` (ou se detectar `"ESP1"` nos últimos 16 bytes de `command_line()[1]`), carrega a tabela de índice em memória e congela arquivos estáticos menores em `shared_freeze()` para leitura *lock-free* entre todas as threads (ou lê sob demanda por `seek` para arquivos maiores).
  - Suporta `If-None-Match` / `ETag` devolvendo `304 Not Modified`.

---

## Critérios de Validação Obrigatórios
Antes de finalizar, execute e reporte os resultados reais de:
1. **Testes unitários (`eutest` / `eui`):**
   - Transpilação `.esp` (`<% %>`, `<%= %>` com escape XSS, `<%== %>`, `<%@ include %>`, strings com aspas e quebras de linha).
   - Parser `multipart/form-data` (campos de texto + arquivo binário + múltiplo + rejeição acima de `max_upload_bytes` + `esp_safe_filename` bloqueando `../../etc/passwd`).
   - Round-trip do overlay `"ESP1"` (anexar em arquivo, ler índice, validar bytes e ETag).
2. **Teste de integração em `ESP_DEV`:**
   - Subir `demo/server.ex` em `ESP_DEV`, testar GET `/`, querystring `?nome=<script>`, upload multipart em `/upload`, CSS em `/css/style.css`, editar `index.esp` com o servidor rodando e confirmar que o próximo `curl` reflete a alteração sem reiniciar.
3. **Teste do Executável Único Portátil (`ESP_PROD` + Overlay `"ESP1"`):**
   - Rodar `tools/esp_build.ex` no `demo/` gerando um único binário compilado com `euc`.
   - Copiar **apenas o binário gerado** para um diretório vazio (`/tmp/esp_isolated_test` — sem `pages/` e sem `public/`).
   - Executar o binário de lá e validar via `curl`:
     - `GET /` (HTML dinâmico + contador atômico `app_inc` incrementando sob requisições concorrentes paralelas).
     - `GET /css/style.css` (servido do overlay `"ESP1"` + `304 Not Modified` com `If-None-Match`).
     - `POST /upload` (multipart gravando em `./uploads/`).
     - `GET /crash` retornando HTTP 500 seguido de `GET /` retornando HTTP 200 (provando isolamento de falha nas threads).

## Restrições
- Compatível com Linux e Windows (trate separadores de caminho e sockets de forma portável).
- Sem dependências externas obrigatórias além do `threaded_euphoria` (stdlib + `std/thread.e` + `std/try.e`).
- Mantenha a base limpa (`.esp_cache/`, `build_gen/`, `tmp/` no `.gitignore`).