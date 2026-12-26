# Relatório de Edge Cases & Benchmarks — `eu-esp` v1 (Bloco 10)

> Resultados reais coletados com `threaded_euphoria v4.2.0-threaded.8` (`6fb90b1`), traduzido com `euc` release (`linux-x64`, 8 CPUs lógicas, WSL2).

---

## 1. Bugs & Achados Encontrados no Bloco 10

| ID | Origem | Achado | Ação |
| :--- | :--- | :--- | :--- |
| **EC-01** | `eu-esp` (`esp/http.e`) | **Colisão `res_json(1)` com tabela interna de `std/map.e`:** `std/map.e` armazena handles como inteiros `1..N` em `eumem:ram_space`, e o slot `1` é uma tabela interna de potências de 2. Chamar `res_json(1)` retornava `{"256":9,...,"1":1,...,"67108864":27,...}` em vez de `"1"`. | **Corrigido:** `esp/http.e` agora registra `g_last_internal_map` (último handle alocado durante o init interno do módulo) e só trata `data` como mapa em `res_json()` quando `data > g_last_internal_map`. Adicionado teste de regressão em `tests/test_edge_cases.ex`. *(Nota residual: números inteiros `> g_last_internal_map` que coincidam com um handle `map:new()` vivo ainda são indistinguíveis em Euphoria sem tipo taggeado — mesmo `[RISK-032]` do `eu-json`.)* |
| **EC-02** | `threaded_euphoria` (`euc` release) | **Aridade incorreta em `thread_create()`:** no `eui`, passar 3 argumentos para uma função de 1 parâmetro falha com erro legível (`expects 1 argument(s), got 3`); no `euc` release, causa `SIGSEGV` direto (descoberto ao rodar o script inicial `bench_esp.ex`). | Script `benchmarks/bench_esp.ex` corrigido (`load_worker(port, raw_req, nreqs)`). |
| **EC-03** | `benchmarks/bench_esp.ex` | **Quantização de `time()`:** no Linux, `time()` retorna granularidade de `10 ms` (dividido por iterações ou requisições individuais), gerando buckets de `0.00ms`/`0.10ms` na latência por requisição individual. Throughput (`req/s` sobre centenas de requisições) é preciso. | Documentado aqui; v1.1 pode usar relógio monotônico de alta resolução (`clock_gettime(CLOCK_MONOTONIC)`) para `p50`/`p95`/`p99` sub-ms. |

### Edge cases validados (`tests/test_edge_cases.ex` — 100% PASS em `eui` e `euc`)

- **HTTP/1.1 & Segurança:** request line malformada (`400`), `Content-Length` inválido (`400`), corpo acima de `max_body_bytes` (`413`), headers acima de `64 KiB` (`431`), headers com `:` no valor, querystring repetida/vazia/com `%ZZ`, path traversal com `%00` (`404`) e `%5c` (`404`).
- **Compilador `.esp`:** arquivo vazio, só HTML (`\r\n`), só código `<% %>`, `%>` dentro de comentários (`--`, `/* */`) e strings (`"..."`, `` `...` ``), ciclo direto (`a -> a`), ciclo de 3 nós (`c1 -> c2 -> c3 -> c1`), `<%= %>` vazio e diretiva desconhecida.
- **Multipart & Uploads:** arquivo de `0` bytes, `filename="../../"`, limpeza de `tmp_path` mesmo quando o handler chama `crash()`, e tempestade de **12 threads** misturando `GET /race-inc`, estáticos e **60 uploads simultâneos** (zero órfãos em `uploads_tmp`, todos os 60 salvos com nomes únicos).
- **Overlay `"ESP1"`:** arquivo `0` bytes, espaços no nome (`/sub/hello world.txt`), rodapé com `index_size` corrompido e arquivo menor que 16 bytes (falha graciosa sem crash).
- **Concorrência & Isolamento:** corrida de criação inicial de `app_inc` exata (`60/60`), `session_set` concorrente em chaves distintas sob o mesmo `ESP_SID` preservando ambas (`v1:v2`), e zero vazamento de status/header/cookie/body entre 12 requisições consecutivas após `/leak`.

---

## 2. Micro-Benchmarks (`euc` release, `cpus=8`)

| Operação | Carga | Tempo | Throughput | Custo/op |
| :--- | :--- | ---: | ---: | ---: |
| `html_escape` (sem escape) | 1 KiB × 50.000 | 0.360 s | **138.889 ops/s** (135,6 MB/s) | 7,2 µs |
| `html_escape` (XSS intenso) | 1.216 B × 50.000 | 1.180 s | **42.373 ops/s** (49,1 MB/s) | 23,6 µs |
| `url_encode` | 40 B × 50.000 | 0.030 s | **1.666.667 ops/s** | 0,6 µs |
| `url_decode` | 66 B × 50.000 | 0.030 s | **1.666.667 ops/s** | 0,6 µs |
| `esp_safe_filename` | 50.000 chamadas | 0.040 s | **1.250.000 ops/s** | 0,8 µs |
| `esp_transpile_file` (c/ include) | 200 arquivos | 0.080 s | **2.500 ops/s** | 0,40 ms |
| `esp_parse_multipart` (1 KiB) | 1.000× | 0.050 s | **20.000 ops/s** (19,5 MB/s) | 50 µs |
| `esp_parse_multipart` (100 KiB) | 100× | 0.110 s | **909 ops/s** (88,8 MB/s) | 1,10 ms |
| `esp_parse_multipart` (1 MiB) | 20× | 0.340 s | **58,8 ops/s** (58,8 MB/s) | 17,0 ms |
| Overlay `"ESP1"` `shared_freeze()` 4 KiB | 20.000 leituras | 0.320 s | **62.500 ops/s** (244,1 MB/s) | 16 µs |
| Overlay `"ESP1"` `seek` 32 KiB | 2.000 leituras | 0.260 s | **7.692 ops/s** (240,4 MB/s) | 130 µs |
| Chamada direta `noop_fn()` | 10.000.000× | < 0.010 s | *(abaixo da resolução de `time()`)* | < 1 ns |
| `try_call()` `noop_fn()` (thread OS isolada) | 1.000× | 0.990 s | **1.010 ops/s** | **990 µs** |

---

## 3. Benchmarks do Servidor HTTP/1.1 (`ESP_PROD`, `euc` release)

### Escalonamento por número de workers (`c = 8` clientes, `400` reqs cada)

| Workers | `GET /ping` (c/ `try_call()`) | `GET /small.css` 4 KiB (overlay `shared_freeze()`) |
| :---: | ---: | ---: |
| `1` | 656 req/s | 8.000 req/s |
| `2` | 1.212 req/s | 10.000 req/s |
| `4` | **1.290 req/s** | **13.333 req/s** |
| `8` | 1.212 req/s | 10.000 req/s |

### Sweep de concorrência (`workers = 4`)

| Rota | Clientes | Requisições OK | Throughput | `p50` / `p95` / `p99` |
| :--- | :---: | :---: | ---: | :--- |
| `GET /ping` | 1 | 200 | 667 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /ping` | 4 | 160 | 1.231 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /ping` | 8 | 320 | 1.231 req/s | 0.10 / 0.10 / 0.10 ms |
| `GET /ping` | 16 | 400 | **1.429 req/s** | 0.10 / 0.20 / 0.20 ms |
| `GET /ping` | 32 | 800 | 1.404 req/s | 0.20 / 0.30 / 0.30 ms |
| `GET /inc` (`app_inc` atômico) | 16 | 400 | 1.250 req/s | 0.10 / 0.20 / 0.20 ms |
| `GET /small.css` (`200` overlay) | 16 | 400 | 10.000 req/s | 0.00 / 0.10 / 0.10 ms |
| `GET /small.css` (`304` `If-None-Match`) | 16 | 400 | **13.333 req/s** | 0.00 / 0.00 / 0.10 ms |

*(Nota: em `p50`/`p95`/`p99`, ver **EC-03** acima sobre a quantização de `time()`.)*

---

## 4. Gargalo Principal Identificado & Recomendações para v1.1

1. **Overhead de `try_call()` (~990 µs/req) é o principal gargalo em rotas dinâmicas:**
   - Estáticos no overlay (`shared_freeze()`, sem `try_call()`) atingem **13.333 req/s** com `w=4`.
   - Rotas dinâmicas (`GET /ping`) ficam em **~1.429 req/s** (~9× abaixo dos estáticos) e param de escalar acima de `w=4` por causa do custo de criar/destruir uma thread OS curta via `try_call()` em cada requisição (e não pelo HTTP parser nem pelo `app_inc`).
   - **Opções para v1.1:**
     - Flag opcional `isolate_per_request` (`1` default seguro; `0` para rotas de alta vazão que já rodam em workers isolados).
     - Suporte a `HTTP/1.1 Keep-Alive` (reduz `accept`/`connect`/`close` TCP, beneficiando estáticos e rotas rápidas).
     - Fast-path `pool_submit()` / supervisor de workers (se um worker sofrer `crash()`, apenas reiniciar aquele worker no pool em vez de spawnar thread por requisição!).
2. **`res_json()` com inteiros:** para eliminar 100% da ambiguidade de handles `std/map.e` em v1.1, considerar helper explícito ou manter `res_json("{\"k\":1}")` para payloads literais.
