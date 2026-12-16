-- Pedido sem endereço: o portal enviava addressId vazio e o cast ''::uuid devolvia
-- "invalid input syntax for type uuid". Agora qualquer valor que não seja um UUID válido
-- cai na mensagem "Escolha seu endereço de entrega.".
create or replace function fenie_private.place_order(p_input jsonb) returns text language plpgsql security definer set search_path='' as $$
declare uid uuid=auth.uid(); rid uuid; existing public.fenie_orders; item jsonb; p public.fenie_products; v jsonb;
 snapshots jsonb='[]'; address_snapshot jsonb; qty integer; total bigint=0; method text=p_input->>'method';
 parts integer; oid text; seen text[]='{}'; item_key text; fingerprint text=md5(p_input::text); addr text=p_input->>'addressId';
begin
 if uid is null or not fenie_private.is_approved() then raise exception 'Cadastro não aprovado.' using errcode='42501'; end if;
 rid=(p_input->>'requestId')::uuid;
 if rid is null then raise exception 'Identificador de solicitação obrigatório.'; end if;
 perform pg_advisory_xact_lock(hashtextextended(uid::text||rid::text,0));
 select * into existing from public.fenie_orders where user_id=uid and request_id=rid;
 if found then
 if existing.payload_hash<>fingerprint then raise exception 'Solicitação já utilizada com outros itens.'; end if;
 return existing.id; end if;
 if jsonb_typeof(p_input->'items') is distinct from 'array' then raise exception 'Itens inválidos.'; end if;
 if jsonb_array_length(p_input->'items') not between 1 and 100 then raise exception 'Selecione entre 1 e 100 opções.'; end if;
 if method is null or method not in ('pix','credito','debito','boleto-avista','boleto-parcelado','combinar') then raise exception 'Pagamento inválido.'; end if;
 parts=case when method='boleto-parcelado' then (p_input->>'installments')::integer else 1 end;
 if parts is null or (method='boleto-parcelado' and parts not between 2 and 6) then raise exception 'Parcelamento inválido.'; end if;
 if length(coalesce(p_input->>'notes',''))>500 then raise exception 'Observação muito longa.'; end if;
 if coalesce(addr,'') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then raise exception 'Escolha seu endereço de entrega.'; end if;
 select to_jsonb(a)-'user_id'-'id' into address_snapshot from public.fenie_addresses a
 where a.id=addr::uuid and a.user_id=uid;
 if address_snapshot is null then raise exception 'Escolha seu endereço de entrega.'; end if;
 for item in select value from jsonb_array_elements(p_input->'items') loop
 if jsonb_typeof(item->'quantity') is distinct from 'number' or not (item->>'quantity' ~ '^[0-9]+$') then raise exception 'Quantidade inválida.'; end if;
 qty=(item->>'quantity')::integer;
 if qty not between 1 and 999 then raise exception 'Quantidade inválida.'; end if;
 item_key=coalesce(item->>'productId','')||':'||coalesce(item->>'variantId','');
 if item_key=any(seen) then raise exception 'Opção repetida.'; end if; seen=array_append(seen,item_key);
 select * into p from public.fenie_products where id=item->>'productId' and active for share;
 if not found then raise exception 'Produto indisponível.'; end if;
 select value into v from jsonb_array_elements(p.variants) where value->>'id'=item->>'variantId';
 if v is null then raise exception 'Opção indisponível.'; end if;
 snapshots=snapshots||jsonb_build_array(jsonb_build_object('productId',p.id,'variantId',v->>'id','name',p.name,'brand',p.brand,
 'volume',v->>'label','size',p.size,'sku',v->>'sku','price',(v->>'price')::integer,'quantity',qty));
 total=total+(v->>'price')::bigint*qty;
 end loop;
 if total>10000000000 then raise exception 'Total acima do limite por solicitação.'; end if;
 insert into public.fenie_orders(user_id,request_id,payload_hash,payment_method,installments,items,address,notes,events,total_cents)
 values(uid,rid,fingerprint,method,parts,snapshots,address_snapshot,coalesce(p_input->>'notes',''),
 jsonb_build_array(jsonb_build_object('text','Solicitação registrada no portal','date',now())),total) returning id into oid;
 return oid;
end $$;
