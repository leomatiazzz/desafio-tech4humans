# Fichas de ideias de performance — testes futuros

Este documento registra abordagens pesquisadas na literatura e no mercado que ficaram como próximos passos após o Experimento 08 (`95,59 req/s`), sem resultados inventados.

---

## Ficha 01: Índice de cobertura (`INCLUDE`) e projeção explícita em `GET /pedidos`

* **Status:** Pesquisada, teste futuro.
* **Origem e referência:**
  * [PostgreSQL 16 Documentation — Index-Only Scans and Covering Indexes](https://www.postgresql.org/docs/16/indexes-index-only-scans.html)
* **O que acredita que ganharia:**
  * O diagnóstico [`diagnostico/04-uso-e-tamanho-indices.txt`](diagnostico/04-uso-e-tamanho-indices.txt) mostrou que a coluna `observacoes` responde por 131 MB dos 163 MB (80%) da tabela `pedidos`, sendo lida por `SELECT *` em `GET /pedidos` sem constar na resposta. Trocar `SELECT *` por `SELECT id, cliente_id, status, criado_em` e incluir `INCLUDE (cliente_id)` no índice `idx_pedidos_status_criado_em` viabilizaria *Index-Only Scan* também na listagem paginada, reduzindo leituras de heap e a latência de `pedidos-por-status` (hoje p95 de 1.413 ms).
* **Como testaria:**
  1. Em um commit isolado, substituir `SELECT *` por colunas explícitas em `api/src/rotas.js` e medir 3x.
  2. Em um segundo commit isolado, recriar o índice com `INCLUDE (cliente_id)` em um novo `.sql` em `banco/`, verificar `Heap Fetches: 0` no `EXPLAIN (ANALYZE, BUFFERS)` e medir 3x.
* **O que precisaria para testar:**
  * Verificar no `diagnostico` o aumento do tamanho do índice com `INCLUDE (cliente_id)` frente ao limite de 512 MB do container do banco.

---

## Ficha 02: Tabela de resumo diário / visão materializada para `GET /relatorios/vendas-por-dia`

* **Status:** Pesquisada, teste futuro.
* **Origem e referência:**
  * [PostgreSQL 16 Documentation — Materialized Views](https://www.postgresql.org/docs/16/rules-materializedviews.html)
* **O que acredita que ganharia:**
  * Após resolver `top-produtos` no Exp 08, `vendas-por-dia` tornou-se a rota mais cara em latência mediana (912 ms sob carga, representando 8% do tráfego). Pré-agregar pedidos, itens e receita por dia em uma visão materializada de ~730 linhas (2 anos) reduziria a consulta de junção sobre ~12.900 itens por período para leitura de até 31 linhas indexadas por data.
* **Como testaria:**
  1. Criar `banco/05-mv-vendas-por-dia.sql` agrupando por `criado_em::date` com índice único na data.
  2. Adaptar `GET /relatorios/vendas-por-dia` em `api/src/rotas.js`, validar `scripts/verificar-contrato.sh comparar` e medir 3x com `scripts/medir.sh`.
* **O que precisaria para testar:**
  * Definir janela aceitável de consistência eventual (ex.: dias fechados imutáveis na visão materializada + consulta em tempo real apenas para o dia corrente).

---

## Ficha 03: Cache em memória (LRU na API ou Redis) para `COUNT(*)` e relatórios

* **Status:** Pesquisada, teste futuro.
* **Origem e referência:**
  * [Redis Documentation — Cache-Aside Pattern](https://redis.io/docs/latest/develop/use/patterns/cache-aside/)
* **O que acredita que ganharia:**
  * Em [`diagnostico/03-explain-rotas-estado-atual.txt`](diagnostico/03-explain-rotas-estado-atual.txt), apenas o `SELECT count(*) FROM pedidos WHERE status = $1` consome 61,9 ms isolado varrendo 300 mil entradas do índice. Armazenar em cache com TTL curto (ex.: 15–60 s) os 4 totais por status e os relatórios reduziria fortemente a carga sobre a única CPU do PostgreSQL.
* **Como testaria:**
  1. Testar primeiro um cache LRU em memória na própria API Node.js (custo de recurso quase nulo, já que a API usa apenas ~27 MB de 256 MB) e medir 3x.
  2. Comparar com um serviço `redis:7-alpine` no `docker-compose.yml` (64 MB de RAM) medindo o ganho junto com o custo extra de container.
* **O que precisaria para testar:**
  * Política clara de TTL/invalidação para evitar contagens desatualizadas quando houver escrita.

---

## Ficha 04: Paginação baseada em cursor (*keyset pagination*) em vez de `OFFSET`

* **Status:** Pesquisada, teste futuro.
* **Origem e referência:**
  * [Use The Index, Luke! — Markus Winand: Fetching the Next Page (No Offset)](https://use-the-index-luke.com/no-offset)
* **O que acredita que ganharia:**
  * Complexidade constante em páginas avançadas de `GET /pedidos?status=&pagina=` (em vez de descartar `OFFSET` linhas a cada página).
* **Como testaria:**
  1. Substituir `OFFSET` por filtro de tupla `WHERE status = $1 AND (criado_em, id) < ($2, $3) ORDER BY criado_em DESC, id DESC LIMIT 20`.
  2. Testar navegação profunda no k6 (páginas 1.000 e 15.000) verificando estabilidade da latência.
* **O que precisaria para testar:**
  * Evolução do contrato da API (v2), pois altera os parâmetros de entrada (`cursor` no lugar de `pagina`), o que violaria a regra de contrato imutável deste desafio.

---

## Ficha 05: Réplica de leitura (*streaming replication*) para isolar relatórios

* **Status:** Pesquisada, teste futuro.
* **Origem e referência:**
  * [PostgreSQL 16 Documentation — Streaming Replication](https://www.postgresql.org/docs/16/warm-standby.html#STREAMING-REPLICATION)
* **O que acredita que ganharia:**
  * Isolar consultas analíticas pesadas das rotas transacionais de clientes, impedindo que relatórios degradem o p95 das buscas de clientes e pedidos.
* **Como testaria:**
  1. Subir um container PostgreSQL standby no `docker-compose.yml` replicando o primário.
  2. Configurar um segundo `pg.Pool` na API direcionando `/relatorios/*` à réplica e comparar latência vs. custo dobrado de CPU/RAM.
* **O que precisaria para testar:**
  * Orçamento de infraestrutura adicional (mais 1 CPU e 512 MB de RAM) e tolerância ao atraso de replicação (*replication lag*).