# argos_flutter

Manda a Argos los errores de una app Flutter (con lo que pasó justo antes), sus logs, cuánto tardan sus peticiones, las trazas de las lentas o fallidas y las métricas que tú definas. Sin `ARGOS_URL` (https) y
`ARGOS_INGEST_TOKEN` no hace nada.

```yaml
dependencies:
  argos_flutter:
    git:
      url: https://github.com/JonathanHerSa/argos-flutter.git
      ref: v0.5.0
```

```dart
final argos = Argos(release: '1.4.0+12')..install();

argos.userId = user.id;                                   // nunca un correo
argos.addBreadcrumb('navigation', '/facturas');
argos.addBreadcrumb('request', 'POST /api/pagos', status: 500);
await argos.captureError(error, stack);                   // errores que sí atrapas
```

Para registrar solas las pantallas visitadas, agrega `ArgosNavigatorObserver(argos)` a `navigatorObservers`
(o a `observers` de `GoRouter`).

Para medir las peticiones HTTP, envuelve todo `main`; cubre `http.Client()` y `http.get/post`:

```dart
void main() => runWithArgos(() => miReporte, () async {
  WidgetsFlutterBinding.ensureInitialized();
  // ...
  runApp(const App());
}, hosts: {'midominio.com'});
```

De cada petición salen método, ruta, duración y estado; las que fallan (5xx o sin respuesta) quedan además en los
logs. Las que fallan o tardan un segundo o más dejan también una traza, igual que una muestra fija del 5 %.

Las peticiones a los dominios de `hosts` llevan la cabecera W3C `traceparent` (salvo que ya la traigan), para que la
traza del servidor cuelgue de la del teléfono; sin `hosts` no se agrega, y nunca en lo que se manda a Argos. En
Flutter web, el servidor debe permitirla en CORS (`Access-Control-Allow-Headers`). Un error capturado en los 10
segundos siguientes a una petición fallida lleva su `traceId`.

`argos.captureDebugPrint()` guarda como
advertencia las líneas de `debugPrint` que dicen que algo falló. Para anotar lo tuyo: `argos.log('No se pudo sincronizar', level: 'error')`. Se envía por lotes cada minuto y
al pasar la app a segundo plano.

## Métricas propias

```dart
argos.count('pedidos.creados');                         // suma; el valor por omisión es 1
argos.gauge('cola.pendientes', 12, {'cola': 'envios'}); // se queda con el último valor
argos.timing('sync.duracion', watch.elapsedMilliseconds); // sync.duracion.count, .p50 y .p95 (ms)
```

Se acumulan en memoria y salen en el mismo lote que los logs: cada minuto y al pasar la app a segundo plano. Cada
teléfono manda lo suyo: Argos suma los contadores y promedia las lecturas y los percentiles, que se calculan sobre lo
medido en ese teléfono desde el lote anterior (con una muestra de hasta 200 valores); no son percentiles de todos los
usuarios.

El nombre empieza con letra y solo lleva letras ASCII, números, `_`, `.`, `-` y `/` (hasta 120; en `timing`, 114).
Las etiquetas son texto, número o booleano, hasta 8; úsalas con pocos valores posibles, nunca ids ni correos. Se
guardan hasta 100 series distintas (nombre y etiquetas) por lote; lo que sobra o no cumple se descarta. Argos además
limita las series por sistema. Requiere Argos con `/ingest/metrics`.

Se compila con `--dart-define=ARGOS_URL=... --dart-define=ARGOS_INGEST_TOKEN=...`. El token queda dentro de la
app: usa uno propio para ella, que solo sirve para enviar.

Antes de salir del teléfono se quitan correos, tokens, contraseñas y números de tarjeta, y las direcciones
pierden su query. Máximo 20 errores por minuto.

## Licencia

[MPL-2.0](LICENSE).
