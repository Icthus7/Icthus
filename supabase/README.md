# Configuración de Supabase para Icthus

## Estado

Este directorio contiene el esquema inicial de cuentas de iglesia y biblioteca compartida. La aplicación todavía no se conecta a Supabase; primero hay que crear las tablas y aplicar las políticas de seguridad.

## Primer paso: crear la base de datos

1. Abre tu proyecto Icthus en Supabase.
2. En el menú lateral entra en **SQL Editor**.
3. Pulsa **New query**.
4. Abre [schema.sql](./schema.sql), copia todo su contenido y pégalo en la consulta.
5. Pulsa **Run**.
6. Comprueba en **Table Editor** que aparecen: `profiles`, `churches`, `church_memberships`, `church_songs`, `church_service_plans` y `church_settings`.

El script activa Row Level Security (RLS), limita los datos a miembros de la misma iglesia y define los roles `admin`, `operator` y `collaborator`. No usa una clave secreta.

## Después de ejecutar el esquema

Todavía no crees tablas manualmente ni pegues una clave secreta en la aplicación. El siguiente paso será conectar el cliente con la **Project URL** y la **Publishable key**, implementar el inicio de sesión y crear la cola de sincronización local.

La primera cuenta creará la iglesia mediante la función `create_church`. Los demás miembros crearán sus propias cuentas y el administrador los asociará por correo con `add_church_member`.

## Importante

- Nunca publiques ni compartas una clave `sb_secret_` o `service_role`.
- La Publishable key está diseñada para el cliente, pero solo es segura cuando RLS y las políticas están bien configuradas.
- No borres el almacenamiento del navegador ni restaures una copia durante esta migración. Los cantos, listas y preferencias actuales se conservarán y se migrarán en una fase posterior.
- La biblioteca bíblica importada y los archivos grandes seguirán disponibles localmente sin conexión; no se subirán automáticamente a la nube.
