# argos_flutter

Manda los errores de una app Flutter a Argos, con lo que pasó justo antes. Sin `ARGOS_URL` (https) y
`ARGOS_INGEST_TOKEN` no hace nada.

```yaml
dependencies:
  argos_flutter:
    git:
      url: https://github.com/JonathanHerSa/argos-flutter.git
      ref: v0.1.0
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

Se compila con `--dart-define=ARGOS_URL=... --dart-define=ARGOS_INGEST_TOKEN=...`. El token queda dentro de la
app: usa uno propio para ella, que solo sirve para enviar.

Antes de salir del teléfono se quitan correos, tokens, contraseñas y números de tarjeta, y las direcciones
pierden su query. Máximo 20 envíos por minuto.

## Licencia

[MPL-2.0](LICENSE).
