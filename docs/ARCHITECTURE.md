# Arquitetura, Filosofia e Ciclo de Vida do `eu-esp`

> Guia didático sobre como o **ESP (Euphoria Server Pages)** funciona por dentro, como ele explora o modelo de threads do **Threaded Euphoria** e por que cada decisão de design foi tomada.

---

## 1. Filosofia do ESP

O ESP nasceu com quatro princípios claros:

1. **Simplicidade estilo ASP Clássico:** você mistura HTML e Euphoria em arquivos `.esp` com apenas quatro tags (`<% %>`, `<%= %>`, `<%== %>`, `<%@ include %>`) e uma API direta (`req_*`, `res_*`, `session_*`, `app_*`). Sem camadas artificiais, sem boilerplates.
2. **Seguro por padrão:**
   - `<%= expr %>` escapa HTML automaticamente contra XSS (`&`, `<`, `>`, `"`, `'`).
   - `esp_safe_filename()` bloqueia path traversal (`../`, `\`), bytes NUL, caracteres inválidos e nomes reservados do Windows.
   - Arquivos estáticos validam segmentos e `canonical_path()` contra fuga de diretório.
   - Falhas fatais (`crash()`) numa rota são isoladas via `THREAD_CRASH_ISOLATE` e viram HTTP `500` sem derrubar o servidor.
3. **Concorrência nativa real sem locks no caminho quente:** em `ESP_PROD`, cada requisição roda em threads OS nativas do `threaded_euphoria` (`std/thread.e`). O contexto de requisição/resposta é naturalmente isolado pelo snapshot por thread da VM.
4. **Deploy em um único executável portátil:** o mesmo projeto que roda com hot-reload em `ESP_DEV` compila via `tools/esp_build.ex` em um **único binário** (`ESP_PROD_BUNDLE`) contendo servidor + páginas `.esp` traduzidas para C + estáticos CSS/JS/imagens no overlay binário `"ESP1"`.

---

## 2. Anatomia do Projeto

| Arquivo | Papel |
| :--- | :--- |
| `esp/server.e` | Loop `accept()` HTTP/1.1, canal bufferizado (`chan_create`), pool de workers, roteamento, middlewares, parser/serializador HTTP, estáticos (`ETag`/`304`), dispatch `ESP_DEV` e `ESP_PROD`. |
| `esp/http.e` | API de contexto por requisição/thread (`req_*`, `res_*`, `session_*`, `app_*`, uploads, `html_escape`, `url_encode`, `url_decode`, `esp_safe_filename`). |
| `esp/multipart.e` | Parser seguro de `multipart/form-data` com `max_upload_bytes`, gravação em `upload_tmp_dir` com nomes únicos e limpeza automática. |
| `esp/compiler.e` | Pré-processador `.esp` → `.e` (com marcadores `-- @esp:<arquivo>:<linha>` e anti-ciclo em `<%@ include %>`) e gerador de `routes_gen.e`. |
| `esp/overlay.e` | Empacotador e leitor do overlay binário `"ESP1"` anexado ao fim do executável compilado pelo `euc`, com cache `shared_freeze()` *lock-free* para arquivos pequenos e `seek` sob demanda para grandes. |
| `tools/esp_build.ex` | CLI de build que transpila páginas, chama `euc -D ESP_PROD_BUNDLE` e anexa o overlay `"ESP1"`. |

---

## 3. Ciclo de Vida de uma Requisição (Passo a Passo)

```mermaid
sequenceDiagram
    participant C as Cliente HTTP
    participant A as Accept Thread (esp_start)
    participant Q as Canal Bufferizado (chan)
    participant W as Worker Thread (std/thread)
    participant T as Thread Isolada (try_call)
    participant S as Shared State (smap / shared_var)

    C->>A: Conexão TCP
    A->>A: select(100ms) + accept()
    A->>Q: chan_send({client_sock, client_ip})
    Q->>W: chan_recv()
    W->>W: read_http_request() (headers, query, form, multipart)
    alt Rota explícita ou compilada (ESP_PROD_BUNDLE)
        W->>T: try_call(run_isolated_dispatch)
        T->>T: Middlewares + Handler (ctx_* privado via snapshot)
        T->>S: app_inc / app_set / session_set (opcional)
        T-->>W: {TRY_OK, {status, headers, cookies, body}} ou {TRY_ERROR, msg}
        W->>W: esp_ctx_cleanup_uploads()
    else Página .esp em ESP_DEV
        W->>W: Verifica mtime/size/hash da página + includes
        W->>W: Transpila para .esp_cache/ se mudou
        W->>W: Executa subprocesso isolado `eui`
        W->>W: Sincroniza sessão/app + limpa uploads não salvos
    else Arquivo estático
        W->>W: Busca no overlay ESP1 (shared_freeze/seek) ou disco
        W->>W: Compara If-None-Match -> 304 ou 200 + ETag
    end
    W->>C: serialize_response() + send_all() + close()
```

### Etapas detalhadas

1. **Inicialização (`esp_start`):**
   - Configura política de crash como `THREAD_CRASH_ISOLATE`.
   - Se compilado com `-D ESP_PROD_BUNDLE` (ou se detectar o magic `"ESP1"` nos últimos 16 bytes do próprio executável), carrega o índice do overlay e congela os arquivos menores com `shared_freeze()`.
   - Abre o socket TCP (`AF_INET`, `SOCK_STREAM`, `SO_REUSEADDR`), faz `bind()` e `listen(128)`.
   - Copia a configuração do servidor para variáveis `w_*` **antes** de criar os workers (para que cada thread herde uma cópia pronta).
   - Cria o canal bufferizado (`num_workers * 16 + 32`) e inicia o pool de threads OS nativas.
2. **Aceitação e distribuição:**
   - A thread principal usa `sockets:select()` com timeout de `100ms` para poder reagir rapidamente ao `esp_stop(srv)`.
   - Cada conexão aceita é enviada como `{client_sock, client_ip}` pelo canal.
3. **Leitura e parsing (`read_http_request`):**
   - Lê headers até `\r\n\r\n` (ou `\n\n`), limitando a `64 KiB` (HTTP `431`).
   - Valida a request line (`METHOD TARGET HTTP/1.x`), separa `path` e `querystring`, decodifica `%XX` e normaliza headers para *lowercase*.
   - Lê `Content-Length` respeitando `max_body_bytes` (HTTP `413`).
   - Se `application/x-www-form-urlencoded`, preenche `form`.
   - Se `multipart/form-data`, delega para `esp_parse_multipart()`, gravando arquivos em `upload_tmp_dir` com nomes únicos e sanitizando `filename`.
4. **Resolução (ordem de prioridade):**
   1. Rotas registradas (`esp_route` ou `routes_gen.e`): prioridade `método exato + rota exata` → `"*" + rota exata` → `método exato + :param` → `"*" + :param`.
   2. Páginas `.esp` sob `pages_dir` (somente em `ESP_DEV`, bloqueando `partials/`, `_*.esp` e `..`).
   3. Estáticos: primeiro overlay `"ESP1"` em memória/executável; depois mounts `esp_static()` e `static_dir`.
   4. `404 Not Found`.
5. **Execução e limpeza:**
   - Em `ESP_PROD`, middlewares e handler rodam dentro de `try_call()`.
   - Mesmo se a rota chamar `crash()`, `esp_ctx_cleanup_uploads()` remove qualquer arquivo temporário que não tenha sido movido via `req_file_save()`.
   - A resposta é serializada (`Content-Length`, `Content-Type`, `Set-Cookie`, `Connection: close`) e enviada com `send_all()` em loop (garantindo entrega completa mesmo em escritas parciais).
6. **Encerramento gracioso (`esp_stop`):**
   - Sinaliza `stop_sv` (`shared_set`), fecha o socket de escuta, fecha o canal (`chan_close`), aguarda todos os workers terminarem (`thread_join`) e destrói o canal (`chan_destroy`).

---

## 4. Como o ESP Usa Threads (e Evita Bugs Clássicos)

No **Threaded Euphoria**, cada thread criada por `thread_create()` recebe um **snapshot isolado** de todas as variáveis globais e de módulo da thread criadora — mas **handles criados em C** (`shared_create`, `mutex_create`, `chan_create`, `shared_freeze`, `smap_create`) continuam compartilhados entre todas as threads.

O ESP transforma essa característica em vantagem:

| Recurso | Onde vive | Precisa de lock? | Por quê |
| :--- | :--- | :---: | :--- |
| `ctx_method`, `ctx_path`, `ctx_query`, `ctx_res_body`, etc. | Variáveis de módulo (snapshot por thread) | **Não** | Cada worker e cada `try_call()` têm sua própria cópia; `esp_ctx_reset()` limpa e reutiliza os mapas entre requisições. |
| Assets pequenos do overlay `"ESP1"` | `shared_freeze()` | **Não** | Memória imutável compartilhada (*lock-free*) entre todas as threads. |
| Assets grandes do overlay `"ESP1"` | Disco (`open` + `seek` + `get_bytes`) | **Não** | Cada leitura abre seu próprio descriptor local; zero disputa de offset. |
| `app_inc(key, delta)` | `shared_var` (`shared_add()`) | **Atômico** | Usa `shared_add()` diretamente após a criação inicial protegida por `g_app_init_mtx` (*double-checked locking*). |
| `app_get` / `app_set` | `std/sync/map.e` (16 shards) | **Sharded** | Contenção mínima mesmo com muitas threads simultâneas. |
| `session_*` | `std/sync/map.e` + `g_session_mtx` | **Sim (curto)** | Serializa `read-modify-write` quando duas requisições da **mesma** sessão chegam juntas. |

### Regra de ouro cross-thread (`std/map.e`)

Em Euphoria, um `std/map.e` é apenas um **inteiro** indexando `eumem:ram_space`, que é local por thread. Por isso, **o ESP nunca retorna handles `std/map` através de `try_call()` ou `chan_send()`**:
- `run_isolated_dispatch()` retorna uma sequence simples `{status, headers, cookies, body, session_snap}`.
- `g_sessions` armazena listas planas `{{chave, valor}, ...}`, nunca handles `map`.

---

## 5. `ESP_DEV` vs `ESP_PROD` vs `ESP_PROD_BUNDLE`

| Aspecto | `ESP_DEV` | `ESP_PROD` | `ESP_PROD_BUNDLE` |
| :--- | :--- | :--- | :--- |
| Execução das páginas `.esp` | Subprocesso isolado `eui` sob demanda | Em processo via `call_proc` + `try_call` | Em processo (traduzidas para C pelo `euc`) |
| Recarga ao editar `.esp` / include | Instantânea (valida `mtime` + tamanho + hash) | Requer reiniciar/recompilar | Requer rodar `tools/esp_build.ex` |
| Arquivos estáticos | Disco (`static_dir` / `esp_static`) | Disco ou overlay | Overlay `"ESP1"` embutido no executável |
| Deploy | Código-fonte + `eui` | Binário + pastas | **Apenas 1 arquivo executável** |
| Uso ideal | Desenvolvimento local (F5 instantâneo) | Testes/serviço com pastas externas | Distribuição portátil em produção |

---

## 6. Como o Pré-processador `.esp` Funciona

`esp/compiler.e` converte cada página `.esp` em um módulo `.e` contendo uma procedure `public procedure esp_page_<slug>()`:

- HTML puro → `res_write("...")` com escape de `\`, `"`, `\r`, `\n`, `\t`, `\0`.
- `<% codigo %>` → código Euphoria emitido diretamente.
- `<%= expr %>` → `res_write_escaped(expr)` (proteção XSS).
- `<%== expr %>` → `res_write(expr)` (HTML cru intencional).
- `<%@ include "partials/header.esp" %>` → expansão estática em tempo de pré-processamento, rastreando a pilha por `canonical_path()` para bloquear ciclos (`a -> b -> a`).
- O scanner de fechamento `%>` ignora strings (`"..."`, `'...'`, `` `...` ``) e comentários (`--`, `/* */`) Euphoria dentro das tags.
- Marcadores `-- @esp:<arquivo>:<linha>` facilitam mapear erros do `.e` gerado de volta para a linha original do `.esp`.

---

## 7. Anatomia do Overlay Binário `"ESP1"`

Quando `tools/esp_build.ex` roda:
1. `esp_build_project()` transpila `pages/**/*.esp` para `build_gen/` (pulando `partials/` e `_*.esp`) e gera `build_gen/routes_gen.e`.
2. `euc -D ESP_PROD_BUNDLE -i . -i build_gen -o <saida> <server.ex>` compila tudo em um único binário nativo.
3. `esp_overlay_pack()` anexa os estáticos ao final do arquivo executável:

```text
+--------------------------------------------------+
| Executável nativo compilado pelo euc (ELF / PE)  |
+--------------------------------------------------+  <-- overlay_start_offset
| Conteúdo bruto concatenado de public/**/*        |
+--------------------------------------------------+  <-- index_pos
| Tabela de índice (LE):                           |
|   u32 count                                      |
|   para cada arquivo:                             |
|     u32 url_len + url_path                       |
|     u64 rel_offset                               |
|     u64 size                                     |
|     u32 mime_len + mime_type                     |
|     u32 etag_len + etag                          |
+--------------------------------------------------+  <-- EOF - 16
| Rodapé fixo de 16 bytes:                         |
|   4 bytes : "ESP1" (magic)                       |
|   8 bytes : overlay_start_offset (u64 LE)        |
|   4 bytes : index_size (u32 LE)                  |
+--------------------------------------------------+  <-- EOF
```

O sistema operacional ignora bytes extras após o executável ELF/PE, e no `esp_start()` o ESP lê os últimos 16 bytes de `command_line()[1]`, valida `"ESP1"` e limites, carrega o índice em memória e entrega tudo sem precisar de nenhuma pasta externa.

---

## 8. Custo da Isolação (`try_call()`) e Filosofia de Performance

Como `std/try.e:try_call()` cria uma thread OS curta por execução para garantir isolamento real de memória e `crash()`, existe um trade-off consciente:
- **Prós:** crash numa rota nunca corrompe nem derruba o servidor; rollback natural de variáveis globais e de contexto; zero vazamento de estado parcial.
- **Custo:** criar/destruir uma thread OS por requisição adiciona latência fixa (quantificada em [`benchmarks/RESULTS.md`](../benchmarks/RESULTS.md)).
- **Estáticos (`200` e `304`)** não passam por `try_call()` — são servidos diretamente do pool de workers com `shared_freeze()`, atingindo o máximo de throughput.
