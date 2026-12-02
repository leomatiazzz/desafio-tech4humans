-- Visão materializada para pré-computar o ranking de produtos por receita (sem pedidos cancelados)
CREATE MATERIALIZED VIEW mv_top_produtos AS
SELECT pr.id,
       pr.nome,
       pr.categoria,
       sum(i.quantidade) AS unidades,
       sum(i.quantidade * i.preco_unitario_centavos) AS receita_centavos
  FROM itens_pedido i
  JOIN pedidos p ON p.id = i.pedido_id
  JOIN produtos pr ON pr.id = i.produto_id
 WHERE p.status <> 'cancelado'
 GROUP BY pr.id, pr.nome, pr.categoria;

-- Índice único necessário para permitir REFRESH MATERIALIZED VIEW CONCURRENTLY em produção
CREATE UNIQUE INDEX idx_mv_top_produtos_id ON mv_top_produtos (id);

-- Índice na ordem exata do ORDER BY da rota /relatorios/top-produtos
CREATE INDEX idx_mv_top_produtos_receita ON mv_top_produtos (receita_centavos DESC, id ASC);

ANALYZE mv_top_produtos;