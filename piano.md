# Mnemonic 0.2.3 · Memoria persistente a durata limitata

Prima proposta per Spectre 0.5.4 e Yacht and Tours (YAT). Base di partenza Mnemonic 0.2.2. Il [pacchetto](mix.exs) sul branch è 0.2.3. Il piano riguarda esclusivamente `spectre_mnemonic`. Per le funzionalità disponibili sul branch `0.2.3` consulta la [guida operativa](docs/STORAGE_AND_RETENTION.md) e l’[esempio eseguibile](example/orders.exs). Gli esempi YAT mostrano come usarli nell'applicazione.

[Caso cliente](#1-cosa-ricorda-lagente) · [Operazioni](#2-operazioni-che-devono-restare-distinte) · [Esempio Spectre](#3-integrazione-proposta-in-spectre) · [TTL e sintesi](#4-regole-del-ciclo-di-vita) · [Storage](#5-storage-e-compatibilità) · [PostgreSQL](#6-postgresql-incluso-nella-libreria) · [Piano di lavoro](#7-ordine-di-implementazione-e-criteri-di-rilascio)

## 1. Cosa ricorda l'agente

**Tutti i clienti identificati hanno memoria persistente.** Il cliente può cambiare dispositivo, tornare dopo settimane o ritrovare l'agente dopo un riavvio. La sua memoria è separata da quella degli altri clienti. Ogni ordine ha un identificatore interno che permette di ridurne o eliminarne la memoria senza coinvolgere gli altri ordini.

Per iniziare propongo **90 giorni di durata massima per ricordo** e **7 giorni di dettaglio dopo la chiusura dell'ordine**. Sono parametri di esempio di YAT. Li configurerei nel runtime, senza fissarli nella libreria.

| Momento | Cosa conserva Mnemonic | Cosa può fare l'agente |
| --- | --- | --- |
| 1 giugno, ore 10 UTC | Il cliente ha scelto un catamarano con skipper e ha chiesto un cambio di orario. | Riprendere la richiesta e verificare l'orario aggiornato. |
| 10 giugno, ordine concluso | YAT comunica la chiusura. I dettagli restano consultabili per altri 7 giorni, entro il TTL. | Rispondere alle domande sul viaggio appena concluso. |
| Dal 17 giugno, dopo la sintesi riuscita | Rimane solo «Catamarano con skipper», collegato all'ordine. | Capire «Vorrei rifare come l'ultima volta» e chiedere conferma. |
| 30 agosto, ore 10 UTC | Scade anche il riepilogo derivato dal ricordo del 1 giugno. | Consultare gli ordini autorizzati se la domanda lo richiede. |
| In qualunque momento | Il cliente può chiedere di eliminare quell'ordine dalla memoria o di svuotarla tutta. | Ripartire senza il contesto eliminato. Gli ordini commerciali rimangono in YAT. |

**YAT.Orders resta la fonte per disponibilità, importi, stato, pagamenti, rimborsi e orari.** Per «A che ora mi imbarco?» Mnemonic aiuta a individuare l'ordine. YAT ne verifica l'appartenenza e legge l'orario corrente. Se ci sono più prenotazioni plausibili, l'agente chiede quale. Se il gestionale è irraggiungibile, segnala che l'orario non è verificabile. Un ricordo da solo non autorizza modifiche o rimborsi.

Anche una prenotazione fatta dodici mesi prima può essere ancora aperta alla scadenza del ricordo. YAT la trova nel gestionale quando serve. La consultazione non rinnova il TTL e non ricopia automaticamente l'ordine in memoria. Una nuova richiesta del cliente può generare un nuovo ricordo.

| Profilo YAT | Backend proposto | Politica |
| --- | --- | --- |
| Visitatore anonimo | RAM, facoltativa | 30 minuti, isolamento per conversazione |
| Cliente, anche senza registrazione ma con identità verificata | PostgreSQL | 90 giorni, sintesi a 7 giorni dalla chiusura |
| Partner, armatore, staff, admin | PostgreSQL, runtime separati dove utile | Durata esplicita per profilo, indipendente dai clienti |

Un visitatore diventa cliente quando YAT può assegnargli un'identità affidabile. Nessuna fusione automatica della conversazione anonima. I profili interni non acquisiscono accesso alla memoria dei clienti tramite il loro ruolo.

## 2. Operazioni che devono restare distinte

| Esigenza | Operazione | Effetto |
| --- | --- | --- |
| Liberare RAM | Limiti dell'Engine o `evict/1` proposto | Rimuove le proiezioni ricostruibili. I dati persistenti validi si possono rileggere. |
| Occupare meno spazio conservando ogni dettaglio | Compressione senza perdita del codec e compattazione fisica dello store | Stessa informazione e stessa scadenza. Nessun riassunto. |
| Leggere un riepilogo mantenendo i dettagli | `summarize/2` con `originals: :keep` | Il richiamo privilegia la sintesi. Gli originali restano consultabili fino al TTL. |
| Conservare **solo** il riepilogo | `summarize/2` con `originals: :replace` | Dopo la verifica della sintesi vengono eliminati dettagli e derivati sostituiti. Operazione irreversibile. |
| Nascondere un ricordo | `forget/2` esistente | Rimozione dalla memoria attiva e oscuramento nelle normali ricerche persistenti. |
| Eliminare un ricordo o un ordine | `erase/2` proposto | Rimozione verificata delle fonti selezionate e dei loro derivati, riepiloghi inclusi. |
| Svuotare la memoria del cliente e ricominciare | `erase_partition/1` con `sealed: false` | Cancella la partizione e apre una nuova generazione per i ricordi futuri. |
| Cancellare e bloccare nuove scritture | `erase_partition/1` con `sealed: true` | Cancella e sigilla la partizione. È il valore predefinito attuale. |

Per YAT sceglierei `:replace` dopo la chiusura. Chi vuole **solo comprimere senza perdere informazioni** può omettere il blocco `retention`, mantenere il TTL e usare la compressione senza perdita. Il [codec esistente](lib/spectre_mnemonic/persistence/store/codec.ex) impiega già `:compressed` per i termini che codifica. La [compattazione fisica attuale](lib/spectre_mnemonic/persistence/compaction.ex) riguarda File. Il risparmio di byte dipende dai dati e lo spazio può rimanere allocato allo store.

## 3. Integrazione proposta in Spectre

### Configurazione dello Stack e dell'applicazione

Un solo Stack e un solo Agent. YAT sceglie il runtime dalla sessione autenticata. Mnemonic deriva la partizione da agente e soggetto. Il modello non può impostare identità, gruppo, backend o scadenza. Qui `automatic: false` lascia a YAT il controllo sui fatti salvati e sulle ricerche esplicite.

```elixir
defmodule YAT.Stack do
  use Spectre.Stack

  install Spectre.Mnemonic, automatic: false, bind: [remember: :save_preference] do
    isolate_by [:agent, :subject]
  end
end

defmodule YAT.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      YAT.Repo,
      {Spectre.Stack.Runtime,
       stack: YAT.Stack,
       name: YAT.CustomerRuntime,
       packages: [
         mnemonic: [
           storage_id: "yat-customers",
           store: :postgres,
           store_opts: [repo: YAT.Repo],
           ttl: :timer.hours(24 * 90),
           retention: [
             summarize_after: :timer.hours(24 * 7),
             summarizer: {:fields, [:boat_type, :skipper]},
             originals: :replace
           ],
           limits: [max_moments_per_scope: 500]
         ]
       ]}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: YAT.Supervisor)
  end
end
```

Il limite di 500 vale per i momenti in RAM di un cliente. Un ordine può produrre più momenti. Al superamento del limite, la ricerca deve poter recuperare i dati ancora validi dallo store. Per installazioni con backend fisso si può dichiarare `store :postgres` nel blocco `install` e lasciare `store_opts` nel runtime. Per un altro profilo si avvia lo stesso Stack con un altro nome, `storage_id` e politica.

### Agent, Server e sessione

Questo flusso minimo salva una preferenza su richiesta esplicita e cerca nel contesto del cliente. Le informazioni sull'ordine arrivano separatamente dal servizio ordini. La ricerca di esempio restituisce testo per mostrare il percorso dei dati. Nell'assistente YAT, il Server usa i risultati come contesto e verifica i dati operativi nel gestionale.

```elixir
defmodule YAT.Server do
  use Spectre.Server, tools: YAT.Stack

  @impl true
  def handle_flow({:memory, :save}, input, ctx) do
    call_tool(ctx, {:mnemonic, :remember},
      %{observation: argument(input.text), options: [kind: :preference]},
      on_result: :saved
    )
  end

  def handle_flow({:memory, :search}, input, ctx) do
    call_tool(ctx, {:mnemonic, :search},
      %{cue: argument(input.text), options: [limit: 5]},
      on_result: :found
    )
  end

  def handle_flow(:unmatched, _input, ctx), do: respond(ctx, "Usa ricorda o cerca.")
  def handle_flow(route, input, ctx), do: super(route, input, ctx)

  @impl true
  def handle_result(:saved, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
    do: respond(ctx, "Preferenza salvata.")

  def handle_result(:saved, _result, ctx),
    do: respond(ctx, "Salvataggio da verificare.")

  def handle_result(:found, {:ok, hits}, ctx) do
    texts =
      for %{record: %{kind: kind, text: t}} <- hits,
          kind in [:preference, :order_note, :group_summary],
          is_binary(t),
          uniq: true,
          do: t
    respond(ctx, if(texts == [], do: "Nessun ricordo.", else: Enum.join(texts, "\n")))
  end

  def handle_result(:found, _error, ctx), do: respond(ctx, "Ricerca non disponibile.")
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)

  defp argument(text), do: text |> String.split(~r/\s+/u, parts: 2, trim: true) |> List.last()
end

defmodule YAT.Agent do
  use Spectre.Agent, stack: YAT.Stack, server: YAT.Server
  router strategies: [:regex]

  flow :memory do
    on :save, regex: ~r/^ricorda\s+\S/iu
    on :search, regex: ~r/^cerca\s+\S/iu
  end
end

defmodule YAT.Chat do
  def open(%{role: :customer, id: id}) when is_binary(id) and byte_size(id) > 0 do
    Spectre.summon(
      agent: YAT.Agent,
      subject: id,
      identity: %{subject: id},
      consumer: self(),
      stack_runtime: YAT.CustomerRuntime,
      gam: [storage: :ephemeral, operations: %{save_preference: [confirm: false]}]
    )
  end

  def open(_), do: {:error, :invalid_account}
end

alice = %{role: :customer, id: "yat-1/customer-42"}
{:ok, pid} = YAT.Chat.open(alice)
{:ok, ^pid} = YAT.Chat.open(alice)
{:ok, turn} = Spectre.Server.input(pid, "ricorda Preferisco il catamarano.")
```

Nell'esempio il comando «ricorda» è esplicito, quindi `confirm: false` evita una seconda conferma. Il consumer attende `{Spectre.Server, ^pid, {:response, ^turn, reply, _meta}}` prima di inviare «cerca catamarano». In produzione YAT costruisce `alice` dalla sessione verificata e usa un ID canonico stabile, univoco anche tra tenant.

Due chiamate uguali con l'agente attivo restituiscono lo stesso PID. Dopo un riavvio può cambiare il PID, mentre la memoria si recupera dalla stessa partizione. **Nessuna modifica a Spectre, a `summon` o all'identità dell'agente.** La durata dei checkpoint GAM è indipendente da Mnemonic. Qui i checkpoint sono effimeri.

### Dall'ordine al ricordo

YAT usa un servizio interno per registrare eventi confermati. `YAT.Orders.fetch_for_account/2` rappresenta una lettura autorizzata del gestionale. L'ordine fornisce una chiave opaca stabile, la revisione e dati già normalizzati. Il `group` è generico per Mnemonic e locale alla partizione. Una preferenza salvata separatamente resta indipendente dall'ordine.

```elixir
defmodule YAT.OrderMemory do
  def target(%{role: :customer, id: id}) when is_binary(id) and byte_size(id) > 0 do
    with {:ok, opts} <-
           Spectre.Mnemonic.Memory.options(YAT.Agent,
             agent: YAT.Agent,
             spectre_server: true,
             identity: %{subject: id},
             stack_runtime: YAT.CustomerRuntime
           ),
         %{engine: engine, scope: {:spectre, _} = scope} <- Map.new(opts) do
      {:ok, [engine: engine, scope: scope]}
    else
      {:error, _} = error -> error
      _ -> {:error, :customer_partition_required}
    end
  end

  def target(_), do: {:error, :invalid_account}

  def record(account, order_id) do
    with {:ok, order} <- YAT.Orders.fetch_for_account(account, order_id),
         {:ok, opts} <- target(account) do
      SpectreMnemonic.remember(
        order.memory_note,
        Keyword.merge(opts,
          persist?: true,
          kind: :order_note,
          group: order.memory_key,
          operation_id: "order-#{order.memory_key}-#{order.revision}",
          metadata: %{boat_type: order.boat_type, skipper: order.skipper}
        )
      )
    end
  end

  def close(account, order_id) do
    with {:ok, order} <- YAT.Orders.fetch_for_account(account, order_id),
         {:ok, opts} <- target(account),
         %DateTime{} = at <- order.closed_at do
      SpectreMnemonic.close_group(order.memory_key, Keyword.put(opts, :closed_at, at))
    else
      {:error, _} = error -> error
      _ -> {:error, :order_still_open}
    end
  end
end
```

`memory_note` è una breve nota redatta dal servizio, priva di dati di pagamento, documenti o trascrizioni integrali. Alla conferma YAT chiama `YAT.OrderMemory.record(alice, order_id)` e alla chiusura `YAT.OrderMemory.close(alice, order_id)`. YAT consegna gli eventi confermati in ordine di revisione, con ritentativi idempotenti. In caso di riapertura `reopen_group/2` annulla la sintesi pianificata. Se la sintesi era già conclusa, i nuovi fatti avranno una propria scadenza. Nessun recupero dei dettagli eliminati.

### Azioni manuali dell'applicazione

Operazioni **alternative**, riservate al codice autorizzato di YAT. La UI presenta un'anteprima con conteggi e chiede conferma per le azioni distruttive. Usa sempre lo stesso soggetto e lo stesso runtime del cliente, anche quando opera un addetto. Queste funzioni non vanno esposte come tool liberi al modello.

```elixir
{:ok, target} = YAT.OrderMemory.target(alice)

case authorized_action do
  {:order, order_id, action} ->
    with {:ok, order} <- YAT.Orders.fetch_for_account(alice, order_id) do
      selector = {:group, order.memory_key}

      case action do
        :add_summary ->
          SpectreMnemonic.summarize(selector, Keyword.put(target, :originals, :keep))

        :keep_only_summary ->
          SpectreMnemonic.summarize(selector, Keyword.put(target, :originals, :replace))

        :preview_erasure ->
          SpectreMnemonic.erase(selector, Keyword.put(target, :dry_run, true))

        {:erase, revision} ->
          SpectreMnemonic.erase(selector, Keyword.put(target, :if_revision, revision))
      end
    end

  :free_ram ->
    SpectreMnemonic.evict(target)

  :reset ->
    SpectreMnemonic.erase_partition(Keyword.put(target, :sealed, false))

  :erase_and_seal ->
    SpectreMnemonic.erase_partition(Keyword.put(target, :sealed, true))
end
```

`target/1` usa [Memory.options/2](lib/spectre/mnemonic/memory.ex) con le dimensioni dello Stack dell'esempio. Se l'installazione usa un `AgentRef` o altre dimensioni occorre passare lo stesso contesto usato in scrittura. Rifiutare scope mancanti, generici o ambigui. Il reset riguarda **una partizione**. Se l'app ha più agenti o runtime per lo stesso cliente deve censire e trattare tutte le partizioni coinvolte.

`erase/2` accetta anche `{:memory, root_id}` per un singolo ricordo. L'anteprima proposta con `dry_run: true` per `erase/2` e con una funzione separata `plan_erase_partition/1` per il cliente restituisce revisione, conteggi per famiglia, derivati coinvolti e store da verificare. La conferma può passare `if_revision:` per evitare di applicare un piano ormai cambiato. Restituire `{:error, :stale_plan}` se serve una nuova anteprima. **In 0.2.2 `erase_partition/1` esegue la cancellazione.** Nessun uso di `dry_run` su questa funzione.

## 4. Regole del ciclo di vita

### TTL nativo nell'Engine

- `ttl` è una durata positiva in millisecondi o `:infinity`. L'omissione mantiene il comportamento precedente. YAT configura sempre una durata finita per i clienti. Un'opzione applicativa autorizzata può solo accorciarla.
- All'ingresso calcolare una volta `expires_at = created_at + ttl` in UTC. Duplicati, letture, riavvio, compattazione, import e ricostruzione degli indici conservano la scadenza originale. Gli aggiornamenti della configurazione si applicano ai nuovi dati. Accorciare la durata dello storico richiede un'operazione esplicita con anteprima.
- `now >= expires_at` esclude immediatamente il record da ricerca, richiamo, lookup, strumenti, grafi, knowledge, esportazione e ricostruzione delle proiezioni. Filtrare prima del limite dei risultati e ricontrollare prima della consegna. L'accesso interno della manutenzione deve ancora trovare i record da rimuovere.
- `valid_until` descrive fino a quando un fatto è valido. Il TTL stabilisce fino a quando si può conservarlo. La validità storica e i record fissati in RAM non aggirano il TTL. [sweep_expired/1](lib/spectre_mnemonic/erasure.ex) oggi tratta la validità temporale e da solo non garantisce la cancellazione.
- L'[Engine](lib/spectre_mnemonic/engine/maintenance_run.ex) pianifica la pulizia anche per clienti inattivi. Indice ordinato in ETS, indice persistente sulle scadenze in PostgreSQL, indice ricostruibile dal log per File. All'avvio recupera il lavoro arretrato. Prima proposta operativa di 500 elementi ogni minuto, configurabile, con ulteriori lotti se necessario. La scadenza è immediata. La rimozione fisica può essere successiva.

### Sintesi e provenienza

1. `close_group/2` pianifica il lavoro a `closed_at + summarize_after`. Il gruppo aperto conserva i dettagli entro il TTL. Un gruppo privo di chiusura scade comunque. Un evento di chiusura duplicato non sposta la data.
2. Una sintesi contiene soltanto fatti ancora validi del gruppo. Per la prima versione `{:fields, [...]}` seleziona i campi ammessi dell'ultima revisione confermata e produce una scheda breve, senza LLM. YAT formatta i valori per la risposta. Prevedere anche l'[adapter di compattazione semantica](lib/spectre_mnemonic/persistence/compact/adapter.ex) con convalida dell'output.
3. Ogni derivato conserva i riferimenti alle fonti, la generazione e la **scadenza minima delle fonti utilizzate**. Vietare sintesi tra clienti o ordini diversi. Se una fonte è cancellata esplicitamente, eliminare anche il derivato, oppure rigenerarlo solo dalle fonti residue. Un riepilogo verificato che sostituisce le fonti conserva la propria scadenza e riferimenti opachi per la futura cancellazione.
4. `:keep` conserva gli originali e rende disponibile un `:group_summary`. Non cambia la politica automatica successiva. `:replace` pubblica la sintesi verificata e ritira i dettagli nella stessa transizione visibile. Poi elimina i contenuti sostituiti e verifica lo store. Se la sintesi è vuota, incoerente o fallisce prima della pubblicazione, conservare i dettagli entro il TTL. Se nel frattempo scadono, prevale la cancellazione.
5. Concorrenza e ripartenza usano revisione, generazione, identificativo idempotente e [PartitionExecutor](lib/spectre_mnemonic/engine/partition_executor.ex). Prima del commit ricontrollare riapertura, scadenze e cancellazioni. Con PostgreSQL usare una transazione. Con File usare marker di commit e ripresa del lavoro interrotto. Una sintesi tardiva non può ripristinare dati cancellati.

### Cancellazione verificabile

La [fase di acquisizione](lib/spectre_mnemonic/intake.ex) crea anche frammenti e riassunti con `task_id: nil`. Perciò `forget({:task, id}, opts)` non basta per eliminare un ordine. Indicizzare la relazione fra gruppo, radici e derivati in tutti gli store. Includere eventi, frammenti, riepiloghi, osservazioni, knowledge, vettori, indici, cache, associazioni, artefatti gestiti e code di riparazione. Per elementi condivisi rimuovere i contributi interessati e ricostruire il resto da fonti valide.

Prima bloccare la visibilità e le vecchie scritture tramite un marker durevole. Poi ripulire le copie gestite, incluse repliche e segmenti File, e verificare. Per la partizione riusare [Erasure](lib/spectre_mnemonic/erasure.ex) e i callback `erase_partition/4` e `verify_erased/4`. Per il sottoinsieme introdurre una capacità dedicata di eliminazione e verifica. Uno store privo di tale capacità deve rifiutare le politiche che la richiedono, senza cancellare l'intera partizione come ripiego.

Un esito `{:ok, report}` di cancellazione implica verifica completata. Un errore parziale restituisce codice, ID operazione e stato della verifica, con ripresa idempotente e dati già invisibili dopo il marker. Conservare solo i metadati tecnici minimi per evitare il ripristino involontario. Anche YAT deve scartare gli eventi della vecchia generazione prima di ripopolare una memoria svuotata.

L'eliminazione riguarda i dati raggiungibili negli store gestiti. Eventuali turni già caricati nel processo, checkpoint, log applicativi, esportazioni, copie esterne e backup richiedono una procedura YAT separata. Dopo il reset, invalidare il contesto conversazionale precedente. Dopo un ripristino, riapplicare cancellazioni e TTL prima di riaprire le letture.

## 5. Storage e compatibilità

Un normalizzatore condiviso tra [installazione Spectre](lib/spectre/mnemonic.ex) e [Engine standalone](lib/spectre_mnemonic/engine/config.ex) valida le opzioni prima dell'avvio. Le dichiarazioni del runtime completano quelle dello Stack. Rifiutare opzioni sconosciute, conflitti, durate non positive, sintesi senza strategia e `storage: :memory` insieme a uno store. Un errore come `store :postgress` deve suggerire `store :postgres`.

| Configurazione | Comportamento |
| --- | --- |
| Nessuna opzione nuova | Preserva lo store esistente, File di default, nessuna nuova scadenza o sintesi. |
| `storage: :persistent` | Usa lo store persistente configurato. |
| `store :file`, `store :postgres`, `store MyApp.Store` | Implicano persistenza. Risoluzione dell'alias o del modulo nel formato `persistent_memory.stores`. |
| `storage: :memory` | Solo ETS. Nessun writer persistente, file di knowledge, snapshot o ripiego su disco. `evict/1` rifiutato perché mancherebbe una copia recuperabile. |
| `stores: [...]` | Configurazione avanzata esistente. Rifiutare la combinazione con `store:` singolo. |

Lo stesso backend in un'applicazione standalone si configura così.

```elixir
{SpectreMnemonic.Engine,
 name: YAT.Memory,
 storage_id: "yat-standalone",
 namespace: "yat",
 store: :postgres,
 store_opts: [repo: YAT.Repo],
 ttl: :timer.hours(24 * 90)}
```

Oggi [Memory](lib/spectre/mnemonic/memory.ex) e [ServerTool](lib/spectre/mnemonic/server_tool.ex) forzano `persist?: true`. Centralizzare la scelta nell'Engine, mantenendo `persist?: false` per le scritture transitorie standalone già supportate. In RAM impedire l'apertura degli store anche con `learn`, consolidamento, manutenzione e cancellazione. Una lista vuota di store non basta a disattivare la persistenza.

Instradare anche [Knowledge.SMEM](lib/spectre_mnemonic/knowledge/smem.ex) sul backend selezionato. File mantiene la compatibilità con `knowledge.smem`. PostgreSQL deve funzionare senza permessi di scrittura nella directory locale dei dati. Collegare `limits.max_moments_per_scope` alle decisioni di [Active.Focus](lib/spectre_mnemonic/active/focus.ex), che oggi legge il limite numerico dalla configurazione globale. Mantenere anche i limiti in byte.

## 6. PostgreSQL incluso nella libreria

Sostituire il [segnaposto Postgres](lib/spectre_mnemonic/persistence/store/postgres.ex) implementando il [behaviour Store.Adapter](lib/spectre_mnemonic/persistence/store/adapter.ex) esistente. **Nessun pacchetto aggiuntivo e nessuna dipendenza Ecto o Postgrex, neppure opzionale, in Mnemonic.** Il percorso PostgreSQL riusa il Repo Ecto dell'applicazione. Pool, connessione e credenziali rimangono in YAT.

### Installazione nell'applicazione

Se esiste già un Repo PostgreSQL, riutilizzarlo. Altrimenti aggiungere le sole dipendenze mancanti al `mix.exs` di YAT. Esempio di versioni per il progetto di prova.

```elixir
[
  {:ecto_sql, "~> 3.14"},
  {:postgrex, "~> 0.23.1"}
]
```

Eseguire `mix deps.get` e, se serve, `mix ecto.gen.repo -r YAT.Repo`. Configurare il Repo con `Ecto.Adapters.Postgres`, registrarlo in `:ecto_repos`, predisporre il database e avviare il Repo prima dello Stack. Dal progetto applicativo eseguire i seguenti comandi una volta disponibili i nuovi task.

```bash
mix spectre_mnemonic.gen.migration -r YAT.Repo --dry-run
mix spectre_mnemonic.gen.migration -r YAT.Repo
mix ecto.migrations -r YAT.Repo
mix ecto.migrate -r YAT.Repo
mix spectre_mnemonic.doctor -r YAT.Repo
```

Il generatore scrive un file come `priv/repo/migrations/20261228120000_create_spectre_mnemonic_v1.exs` da revisionare e versionare in YAT. `ecto.migrate` applica tutte le migration pendenti del Repo. In release si usa il migrator dell'app prima dell'avvio degli Engine. Nessuna creazione automatica di tabelle all'avvio o commutazione silenziosa su File in caso di guasto.

- Distribuire il template in `priv/` come testo. `up/0` e `down/0` contengono SQL autonomo e versionato. La generazione funziona senza connessione e senza avviare lo Stack. `--dry-run` mostra percorso e SQL. Un secondo lancio riconosce la stessa versione, senza sovrascrivere file. Gli aggiornamenti producono migration incrementali. Il rollback iniziale rifiuta tabelle con dati sotto lock e senza `CASCADE`.
- Ricavare percorso e Repo dalla configurazione Ecto. Con più Repo chiedere `-r` ed elencare i moduli disponibili. Supportare `--schema` e `--table-prefix`, corrispondenti a `store_opts: [schema: "public", table_prefix: "mnemonic"]`. Stessa validazione e quotatura dei nomi nei task e nell'adapter. Query parametrizzate per i valori.
- `doctor` controlla in sola lettura dipendenze, Repo, connessione, schema, versione, tabelle, colonne, indici e privilegi. Funziona anche se l'Engine non parte. Supporta `--format json` e termina con stato diverso da zero se trova errori.

### Diagnostica

L'adapter controlla a runtime i moduli disponibili e invoca dinamicamente il Repo per query e transazioni. File e RAM non caricano moduli SQL. Engine e task Mix condividono `%SpectreMnemonic.StoreError{code: ..., store: :postgres, message: ..., hint: ..., retryable?: ...}`. Mostrare il rimedio preciso senza credenziali, parametri SQL o contenuti dei clienti.

```text
[mnemonic.postgres.missing_dependencies] Postgrex is unavailable.
Add {:postgrex, "~> 0.23.1"} to the application's mix.exs.
Run mix deps.get, then mix spectre_mnemonic.doctor -r YAT.Repo.

[mnemonic.postgres.migration_pending] YAT.Repo requires Mnemonic schema v1.
Found priv/repo/migrations/20261228120000_create_spectre_mnemonic_v1.exs.
Run mix ecto.migrate -r YAT.Repo.
```

| Codice dopo `mnemonic.postgres.` | Indicazione da mostrare |
| --- | --- |
| `missing_dependencies` | Elencare solo le dipendenze assenti nell'app. Se il Repo impedisce già la compilazione, documentare la correzione nella guida. |
| `repo_required`, `repo_not_found`, `invalid_repo` | Mostrare `store_opts: [repo: YAT.Repo]`, nome del modulo o adapter atteso. |
| `repo_not_started` | Spostare il Repo prima dello Stack nel supervisore. |
| `connection_failed`, `authentication_failed` | Distinguere timeout, connettività e autenticazione. Ritentare solo gli errori transitori. |
| `schema_missing`, `tables_missing`, `migration_pending` | Distinguere schema assente, migration da generare e file da applicare. |
| `schema_outdated`, `schema_incompatible`, `insufficient_privileges` | Mostrare versione attesa e trovata, oggetto mancante o privilegio necessario. |

### Contratto dati dello store

- Schema v1 con versione, registro dei record, eventi di knowledge, relazioni di provenienza, scadenze, gruppi e lavori di manutenzione. Separare le colonne interrogabili dall'envelope binario versionato. Indicizzare `storage_id`, namespace, scope, famiglia, ID, sequenza, gruppo e scadenza secondo le query. Nessuna estensione PostgreSQL obbligatoria.
- Ogni accesso puntuale include Engine e partizione. Replay paginato per sequenza, con verifica dell'identità dopo la decodifica. Deduplicazione per partizione e record. Stessa chiave e stesso digest recuperano l'esito, digest diverso produce conflitto. Rispettare marker, generazioni e confini dei batch anche dopo un arresto.
- Validare dimensioni, versione, integrità e struttura del payload. Decodifica Erlang con `[:safe]` e tipi ammessi noti anche al primo avvio. Evitare la creazione di atomi da dati esterni. Dichiarare solo le capacità implementate e verificarle tramite [Store.Conformance](lib/spectre_mnemonic/persistence/store/conformance.ex).

## 7. Ordine di implementazione e criteri di rilascio

### Stato del branch `0.2.3`

| Area | Verifica disponibile |
| --- | --- |
| File, RAM, TTL, gruppi e ripresa | [Test di integrazione](test/integration/retention_test.exs) e [riavvio del consumer minimale](test/fixtures/minimal_consumer/storage.exs) |
| Spectre | [Esempio ordini](example/orders.exs) con due clienti, doppio `summon`, domanda all'agente, riepilogo, cancellazione e reset |
| PostgreSQL | [Prova su cluster temporaneo](test/fixtures/postgres/run.sh) con generazione, schema personalizzato, replica, rollback, diagnostica e tre avvii della BEAM |
| Guasti | Il [test sulle riparazioni](test/persistence/repair_lifecycle_test.exs) simula una consegna tardiva. Le prove di integrazione coprono anche un Repo spento e un arresto prima o dopo la pubblicazione del riepilogo. |
| Distribuzione | Template in `priv/templates`, driver SQL solo nel progetto di prova, controlli aggiunti alla [CI](.github/workflows/ci.yml) |

I punti 3, 5 e 6 mantengono aperte le verifiche di rilascio su upgrade, monitoraggio dei guasti e adozione in YAT. Il formato iniziale è v1. Un aggiornamento a uno schema successivo richiederà una nuova migration. Il worker limita il numero di partizioni per ciclo. La manutenzione di una singola partizione può leggere il log completo su File. Prima di scegliere i limiti in produzione, misurare latenza e dimensioni sullo storico reale di YAT. L'applicazione resta responsabile del trasferimento dei dati precedenti e delle copie esterne.

### Criteri di rilascio

- [x] **1 · Memoria cliente su File.** Fissare con test la semantica attuale di isolamento, doppio `summon`, reset e sigillo. Introdurre configurazione, scadenze e provenienza per ogni famiglia. Test con orologio controllabile al millisecondo precedente, esatto e successivo alla scadenza.
- [x] **2 · Pulizia e sintesi.** Prima rendere affidabile la rimozione selettiva, poi abilitare `:replace`. Provare due clienti, due ordini dello stesso cliente e una preferenza indipendente. Eliminare un ordine già riassunto senza toccare gli altri dati. Ripetere dopo espulsione da ETS, riavvio e ricostruzione degli indici.
- [ ] **3 · PostgreSQL.** In un'app di test separata con database reale verificare generazione, doppio lancio, migrazione, diagnostica, upgrade, rollback a vuoto e rifiuto del rollback con dati. Ripetere gli stessi test di durata e cancellazione di File, con due Engine nello stesso database e riavvio in una BEAM nuova.
- [x] **4 · RAM e distribuzione.** Provare il pacchetto Hex senza driver SQL. File e RAM funzionano, PostgreSQL produce l'errore guidato. Verificare assenza di scritture locali in modalità RAM e PostgreSQL, compresi `learn` e manutenzione.
- [ ] **5 · Guasti e osservabilità.** Simulare chiusura duplicata, riapertura, sintesi fallita, TTL durante una sintesi, database indisponibile, arresto fra pubblicazione e pulizia e riparazione tardiva di una replica. Esporre conteggi, ritardo della pulizia più vecchia, errori e verifiche pendenti tramite telemetria e `health/1`, senza testo o ID cliente.
- [ ] **6 · Adozione in YAT.** Aggiornare guida ed esempio completo. Prima del passaggio censire lo storico senza TTL. Produrre un'anteprima per partizione usando le date originali, isolare i record senza data o provenienza ricostruibile e approvare esplicitamente le rimozioni. Il cambio File → PostgreSQL richiede trasferimento verificato di dati, scadenze e marker. Riattivare le scritture dopo il confronto dei conteggi. Un ritorno al vecchio store richiede riallineamento, incluse le cancellazioni.

**Prima consegna utile per YAT** — un cliente ritrova il proprio ordine dopo un riavvio, può mantenerne solo il riepilogo, cancellarlo singolarmente o svuotare la memoria e ripartire. Il TTL continua a funzionare anche se quel cliente non torna mai più.
