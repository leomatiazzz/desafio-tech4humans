# De 2,86 a 95,59 req/s: diagnóstico empírico, efeitos colaterais e otimização de uma API sob restrição de recursos

## 1. Resumo
Uma API de loja virtual (Node.js e PostgreSQL 16), limitada a 1 CPU / 512 MB no banco e 0,5 CPU / 256 MB na API, operava saturada na linha de base: 2,86 requisições por segundo (req/s), mediana de 1.358,7 ms, p95 de 21.403,2 ms (tempo máximo sentido por 95% das requisições) e p99 de 25.032,3 ms (99%), com 98,6% de CPU no banco. Após oito experimentos medidos — incluindo regressões, mudanças sem ganho de vazão e ajustes isolados — guiados por planos de execução (`EXPLAIN`), a vazão saltou 33,4 vezes para 95,59 req/s (+3.242%), o p95 caiu 94,9% (1.084,3 ms) e o p99 caiu 93,9% (1.520,4 ms), preservando o contrato sem ampliar recursos.

## 2. Contexto e diagnóstico
A API serve sete rotas de leitura sobre 100 mil clientes, 20 mil produtos, 500 mil pedidos e 1,5 milhão de itens. Na [linha de base](../resultados/20261120-203117-00-linha-de-base/resumo.txt), a CPU do banco travou em 98,6% enquanto a API ficou em 10,1%, concentrando a contenção no banco e nas conexões.

A inspeção do código e dos diagnósticos salvos evidenciou seis gargalos:
1. **Conexões efêmeras:** `api/src/db.js` abria e fechava uma conexão nova (`new Client()`) por consulta.
2. **Sem índices secundários:** `banco/01-estrutura.sql` tinha só chaves primárias, forçando varreduras completas em 500 mil pedidos e 1,5 milhão de itens.
3. **Consultas N+1:** `GET /clientes/:id/pedidos` fazia uma busca inicial seguida de dezenas de consultas individuais em laços.
4. **Agregação na API e logs extensos:** `vendas-por-dia` somava milhares de linhas em JavaScript e `api/src/server.js` imprimia o JSON inteiro da resposta no `stdout` ([log da API](../diagnostico/02-amostra-log-api.txt)).
5. **Coluna `observacoes` obesa:** `pedidos` ocupa 163 MB, sendo 131 MB (80%) só de `observacoes` ([tamanhos e índices](../diagnostico/04-uso-e-tamanho-indices.txt)), lida por `SELECT *` em `GET /pedidos` sem ser retornada.
6. **Domínio de `top-produtos`:** só essa rota (2% da carga) gastava 1.525,9 ms isolada com `work_mem=16MB` ([EXPLAIN rotas](../diagnostico/03-explain-rotas-estado-atual.txt)) e 2.041,6 ms com transbordo em disco (*spill*) de 5.935 blocos sob `work_mem=4MB` ([EXPLAIN 4 MB](../diagnostico/05-explain-top-produtos-work-mem-4mb.txt)).

Hipóteses: (i) conexões avulsas gastam CPU em negociações repetidas; (ii) falta de índices gera varreduras lineares; (iii) N+1 acumula latência de rede; (iv) agregar na API eleva RAM e tráfego; (v) `work_mem` alto disputa cache do sistema nos 512 MB, enquanto `work_mem` baixo causa transbordo em disco em `top-produtos`; (vi) pré-computar `top-produtos` libera a CPU do banco para todas as rotas.

## 3. Estado da arte

### Processos, conexões e Lei de Amdahl
O PostgreSQL usa modelo multiprocesso, alocando processo e memória por conexão (Stonebraker & Rowe, 1986; Hellerstein et al., 2007). A documentação do `node-postgres` (2024) indica `pg.Pool` para reaproveitar sessões. Pela Lei de Amdahl (Amdahl, 1967), otimizar um componente fora do caminho crítico (API ociosa) não eleva a vazão enquanto o gargalo dominante (banco em ~100% de CPU) persistir.

### Indexação, busca parcial e paginação
Chaves estrangeiras no PostgreSQL não recebem índices automáticos, mantendo junções em tempo linear $O(N)$ em vez de logarítmico $O(\log N)$ (PostgreSQL, 2024a). Em buscas por trecho de texto (`ILIKE '%termo%'`), índices B-Tree comuns não atuam e a busca por palavras inteiras (`tsvector`) falha em fragmentos; índices GIN com `pg_trgm` (trigramas) resolvem o caso (PostgreSQL, 2024b). Já `OFFSET` profundo descarta milhares de registros, motivando paginação por cursor (*keyset*) quando o contrato permite (Winand, 2012).

### Planejador, memória e visões materializadas
No PostgreSQL 16, `random_page_cost` (padrão 4,0) modela discos mecânicos e cai para ~1,1 em SSDs (PostgreSQL, 2024c); `work_mem` aplica-se *por operação* de hash/ordenação simultânea, pressionando containers pequenos; e `max_parallel_workers_per_gather` define processos paralelos por consulta (PostgreSQL, 2024d). Para agregações históricas pesadas, visões materializadas (`MATERIALIZED VIEW`) gravam o resultado pré-calculado em tabela indexável, trocando atualização imediata por leitura em submilissegundos (PostgreSQL, 2024e).

## 4. Alternativas consideradas

| Alternativa | Custo | Desempenho | Risco | Esforço |
|---|---|---|---|---|
| **A: Otimização no código/banco (pool, índices, JOIN, GROUP BY, tuning)** | Nulo | Alto nas rotas do dia a dia; limitado em `top-produtos` | Baixo | Médio |
| **B: Visão materializada (`mv_top_produtos`)** | Mínimo (~1,5 MB) | Altíssimo em `top-produtos` e vazão | Médio (atualização não imediata) | Baixo |
| **C: Cache em memória na API (LRU) ou Redis externo** | Nulo (LRU) / Médio (Redis) | Altíssimo em relatórios repetidos | Médio (invalidação/réplicas) | Médio |
| **D: Escala vertical (mais CPU/RAM no compose)** | Alto | Proporcional à CPU; mascara N+1/Seq Scan | Muito baixo | Baixo |
| **E: Paginação por cursor (*keyset*) e `tsvector`** | Nulo | Alto em páginas profundas | Alto (quebra contrato/`ILIKE`) | Baixo |

Descartes específicos: **PgBouncer** foi descartado frente ao `pg.Pool` por exigir outro container para 1 réplica da API; **`Promise.all`** no N+1 saturaria o pool sob concorrência; **`tsvector`** (palavras inteiras) não atende fragmentos como `lumin`; **cache LRU na API** perde coerência com múltiplas instâncias, e **Redis** ou **escala vertical** elevariam custo antes de esgotar ganhos gratuitos.

## 5. Solução escolhida e por quê
Combinaram-se **A e B**: primeiro corrigir desperdícios sem custo extra (pool, índices, JOIN, `GROUP BY` e calibração conservadora), depois eliminar a varredura de 1,5 milhão de linhas em `top-produtos` via `MATERIALIZED VIEW` com índice único (habilitando `REFRESH CONCURRENTLY`). A escolha preservou os limites originais (1 CPU / 512 MB no banco; 0,5 CPU / 256 MB na API) e as 42 checagens de contrato, evitando novos serviços como Redis ou réplicas de leitura.

## 6. Experimento e resultado

Mediana de 3 execuções (`medir.sh`, 20 usuários virtuais, 60 s, semente 42):

| Mudança | Hipótese | p95 antes → depois | req/s antes → depois | CPU / RAM (mediana) | Pasta (mediana) | Conclusão |
|---|---|---|---|---|---|---|
| **00: Base** | Estado original | 21.403,2 ms (p99: 25.032) | 2,86 | Banco: 98,6% / 386 MB<br>API: 10,1% / 32 MB | [00-base](../resultados/20261120-203117-00-linha-de-base/resumo.txt) | CPU do banco saturada. |
| **01: `pg.Pool`** | Reuso reduz conexões | 21.403 → 17.399 ms (-18,7%) | 2,86 → 3,59 (+25,5%) | Banco: 97,8% / 403 MB<br>API: 8,0% / 37 MB | [01-pool](../resultados/20261120-205913-01-pool-conexoes/resumo.txt) | Rota `cliente` caiu 68,8%. |
| **02: 7 índices + `pg_trgm`** | Índices evitam varreduras | 17.399 → 5.721 ms (-67,1%) | 3,59 → 17,70 (+393%) | Banco: 94,8% / 415 MB<br>API: 30,2% / 54 MB | [02-indices](../resultados/20261120-214239-02-indices-banco/resumo.txt) | Alto ganho, mas agrupou 7 índices (validados depois via EXPLAIN). |
| **03: JOIN pedidos** | Sem N+1 reduz rede | 5.721 → 6.915 ms (+20,9%) | 17,70 → 18,10 (+2,3%) | Banco: 97,2% / 412 MB<br>API: 26,0% / 54 MB | [03-nplusone](../resultados/20261120-221922-03-sem-nplusone/resumo.txt) | Rota caiu 59,1% (741 ms), mas p95 geral piorou ao deslocar fila. |
| **04: `GROUP BY` vendas** | Agregar no SQL alivia API | 6.915 → 7.166 ms (+3,6%) | 18,10 → 20,03 (+10,7%) | Banco: 98,7% / 417 MB<br>API: 4,5% / 26 MB | [04-vendas](../resultados/20261120-223808-04-agregacao-vendas/resumo.txt) | Mediana caiu a 95,1 ms e RAM/CPU da API caíram pela metade. |
| **05: 5 parâmetros PG** | Calibrar SSD/RAM/1 CPU | 7.166 → 1.484 ms (-79,3%) | 20,03 → 22,93 (+14,5%) | Banco: 97,6% / 422 MB (máx. 512)<br>API: 4,0% / 26 MB | [05-tuning](../resultados/20261120-230751-05-tuning-postgres/resumo.txt) | **Regressões:** p99 foi a 24,7 s, `top-produtos` a 25,8 s, RAM bateu 512 MB; `shared_buffers=128MB` já era padrão. |
| **06: Log sem `resposta`** | Tirar payload do log | 1.484 → 6.888 ms (sessão nova) | 22,93 → 20,84 (-9,1%) | Banco: 95,9% / 412 MB<br>API: 4,8% / 24 MB | [06-log](../resultados/20261201-204340-06-log-sem-corpo/resumo.txt) | **Sem ganho de vazão** (Lei de Amdahl: API ociosa), mas corrige exposição de dados. |
| **07: `work_mem` 4 MB** | Isolar `work_mem` (vs 06) | 6.888 → 1.213 ms (-82,4%) | 20,84 → 19,94 (-4,3%) | Banco: 97,2% / 354 MB<br>API: 2,8% / 26 MB | [07-workmem](../resultados/20261201-210200-07-work-mem-padrao/resumo.txt) | **Trade-off:** liberou 58 MB e derrubou p95, mas transbordo em disco piorou `top-produtos` a 33,8 s (p99: 32,3 s). |
| **08: `mv_top_produtos`** | Pré-computar ranking (vs 07) | 1.213 → 1.084 ms (p99: 1.520) | 19,94 → 95,59 (+379%) | Banco: 101,3% / 493 MB<br>API: 16,4% / 27 MB | [08-mv](../resultados/20261201-213719-08-mv-top-produtos/resumo.txt) | **Salto decisivo:** SQL caiu de 2.041 ms para 0,33 ms ([EXPLAIN MV](../diagnostico/06-explain-top-produtos-mv.txt)); 33,4x vs base. |

![Evolução da vazão em requisições por segundo por experimento](img/vazao-por-experimento.png)

![Evolução das latências p95 e p99 em segundos por experimento, evidenciando regressões e trade-offs](img/latencia-p95-p99-por-experimento.png)

**O que não saiu como esperado:** Exps 02 e 05 agruparam mudanças demais. Exp 03 piorou o p95 (+20,9%) por deslocar contenção. Exp 05 escondeu que `shared_buffers=128MB` era o padrão ([parâmetros](../diagnostico/01-parametros-postgres.txt)), levou a RAM a 512 MB e degradou `top-produtos` (25,8 s). Exp 06 não elevou req/s porque a API já estava ociosa. Exp 07 isolou o conflito do `work_mem`: liberou cache do sistema (-82,4% no p95), mas gerou transbordo em disco em `top-produtos` (33,8 s), apontando direto para o Exp 08.

## 7. Limites e testes futuros
1. **Consistência eventual (dados defasados):** o ranking de `mv_top_produtos` só reflete novas vendas quando recalculado; se o negócio exigir saldo em tempo real sob escritas constantes, a solução perde validade e exige agregação incremental.
2. **Novos gargalos:** o banco segue em ~100% de CPU atendendo ~5.775 req/min, agora limitado por `vendas-por-dia` (912 ms) e `pedidos-por-status` (p95 de 1.413 ms por `COUNT(*)`, `OFFSET` e leitura de `observacoes`).
3. **Sessões distintas e escritas:** Exps 00–05 rodaram em 20/11 e Exps 06–08 em 01/12 em volume recém-recriado (por isso 07–08 comparam contra 06). Cargas intensas de escrita penalizariam os índices atuais. Próximos passos estão em [proximos-testes.md](../proximos-testes.md).

## 8. Referências
1. Amdahl, G. M. (1967). *Validity of the single processor approach to achieving large scale computing capabilities*. AFIPS Spring Joint Computer Conference, 483–485. https://doi.org/10.1145/1465482.1465560. Acessado em 01/12/2026.
2. Hellerstein, J. M., Stonebraker, M., & Hamilton, J. (2007). *Architecture of a Database System*. Foundations and Trends in Databases, 1(2), 141–259. https://dsf.berkeley.edu/papers/fntdb07-architecture.pdf. Acessado em 20/11/2026.
3. Node-Postgres Team. (2024). *pg.Pool — node-postgres Documentation*. https://node-postgres.com/apis/pool. Acessado em 20/11/2026.
4. PostgreSQL Global Development Group. (2024a). *Chapter 11. Indexes*. PostgreSQL 16 Documentation. https://www.postgresql.org/docs/16/indexes.html. Acessado em 20/11/2026.
5. PostgreSQL Global Development Group. (2024b). *F.35. pg_trgm — support for similarity of text using trigram matching*. PostgreSQL 16 Documentation. https://www.postgresql.org/docs/16/pgtrgm.html. Acessado em 20/11/2026.
6. PostgreSQL Global Development Group. (2024c). *20.7. Query Planning (random_page_cost)*. PostgreSQL 16 Documentation. https://www.postgresql.org/docs/16/runtime-config-query.html#RUNTIME-CONFIG-QUERY-CONSTANTS. Acessado em 01/12/2026.
7. PostgreSQL Global Development Group. (2024d). *20.4. Resource Consumption (work_mem e max_parallel_workers_per_gather)*. PostgreSQL 16 Documentation. https://www.postgresql.org/docs/16/runtime-config-resource.html#GUC-WORK-MEM. Acessado em 20/11/2026.
8. PostgreSQL Global Development Group. (2024e). *41.3. Materialized Views*. PostgreSQL 16 Documentation. https://www.postgresql.org/docs/16/rules-materializedviews.html. Acessado em 01/12/2026.
9. Stonebraker, M., & Rowe, L. A. (1986). *The Design of POSTGRES*. Proceedings of the 1986 ACM SIGMOD International Conference on Management of Data, 340–355. https://dl.acm.org/doi/10.1145/16856.16888. Acessado em 20/11/2026.
10. Winand, M. (2012). *Use The Index, Luke! — Fetching the Next Page (No Offset)*. https://use-the-index-luke.com/no-offset. Acessado em 20/11/2026.

## 9. Uso de IA
Utilizei IA generativa como copiloto na configuração do WSL 2/Docker, formulação de hipóteses, cálculo automatizado das medianas dos arquivos de `resultados/`, geração dos gráficos a partir dos dados medidos e revisão textual. Todas as alterações de código e SQL foram executadas por mim, validadas com `scripts/verificar-contrato.sh`, diagnosticadas com `EXPLAIN (ANALYZE, BUFFERS)` reais em `diagnostico/` e medidas três vezes pelo `scripts/medir.sh`, com conferência manual de cada fonte citada.