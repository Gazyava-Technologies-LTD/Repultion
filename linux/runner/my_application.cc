#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* main_window;
  GtkWidget* view;
  gulong drop_handler_id;
  gulong drag_motion_handler_id;
  gulong drag_leave_handler_id;
  gboolean is_dragging_files;
  GtkWidget* active_file_dialog;
  FlMethodChannel* drop_channel;
  FlMethodChannel* file_picker_channel;
  FlMethodChannel* window_chrome_channel;
};

struct FilePickerRequest {
  MyApplication* app;
  FlMethodCall* method_call;
  gboolean pick_directory;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static void append_utf8_path(FlValue* list, const gchar* path) {
  if (path == nullptr || path[0] == '\0') {
    return;
  }
  if (!g_utf8_validate(path, -1, nullptr)) {
    return;
  }
  fl_value_append_take(list, fl_value_new_string(path));
}

static void clear_drop_handler(MyApplication* self) {
  if (self->view != nullptr) {
    if (self->drop_handler_id != 0) {
      g_signal_handler_disconnect(self->view, self->drop_handler_id);
      self->drop_handler_id = 0;
    }
    if (self->drag_motion_handler_id != 0) {
      g_signal_handler_disconnect(self->view, self->drag_motion_handler_id);
      self->drag_motion_handler_id = 0;
    }
    if (self->drag_leave_handler_id != 0) {
      g_signal_handler_disconnect(self->view, self->drag_leave_handler_id);
      self->drag_leave_handler_id = 0;
    }
    g_object_remove_weak_pointer(G_OBJECT(self->view),
                                 reinterpret_cast<gpointer*>(&self->view));
    self->view = nullptr;
  } else {
    self->drop_handler_id = 0;
    self->drag_motion_handler_id = 0;
    self->drag_leave_handler_id = 0;
  }
  self->is_dragging_files = FALSE;
}

static void notify_drag_state_changed(MyApplication* self, gboolean dragging) {
  if (self->is_dragging_files == dragging) {
    return;
  }
  self->is_dragging_files = dragging;
  if (self->drop_channel != nullptr) {
    g_autoptr(FlValue) val = fl_value_new_bool(dragging);
    fl_method_channel_invoke_method(self->drop_channel, "onDragStateChanged",
                                    val, nullptr, nullptr, nullptr);
  }
}

static gboolean on_drag_motion(GtkWidget* /*widget*/,
                               GdkDragContext* /*context*/,
                               gint /*x*/,
                               gint /*y*/,
                               guint /*time*/,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  notify_drag_state_changed(self, TRUE);
  return FALSE;
}

static void on_drag_leave(GtkWidget* /*widget*/,
                          GdkDragContext* /*context*/,
                          guint /*time*/,
                          gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  notify_drag_state_changed(self, FALSE);
}

static void file_picker_request_free(gpointer data, GClosure* /*closure*/) {
  FilePickerRequest* req = static_cast<FilePickerRequest*>(data);
  if (req == nullptr) {
    return;
  }
  if (req->method_call != nullptr) {
    g_autoptr(FlValue) empty = req->pick_directory ? fl_value_new_null()
                                                   : fl_value_new_list();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(empty));
    fl_method_call_respond(req->method_call, response, nullptr);
    g_clear_object(&req->method_call);
  }
  if (req->app != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(req->app),
                                 reinterpret_cast<gpointer*>(&req->app));
    req->app = nullptr;
  }
  g_free(req);
}

static void on_file_picker_response(GtkDialog* dialog,
                                    gint response_id,
                                    gpointer user_data) {
  FilePickerRequest* req = static_cast<FilePickerRequest*>(user_data);
  if (req->method_call != nullptr) {
    g_autoptr(FlValue) result = nullptr;
    if (req->pick_directory) {
      if (response_id == GTK_RESPONSE_ACCEPT) {
        gchar* folder = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
        if (folder != nullptr && folder[0] != '\0' &&
            g_utf8_validate(folder, -1, nullptr)) {
          result = fl_value_new_string(folder);
        }
        g_free(folder);
      }
      if (result == nullptr) {
        result = fl_value_new_null();
      }
    } else {
      result = fl_value_new_list();
      if (response_id == GTK_RESPONSE_ACCEPT) {
        GSList* files =
            gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(dialog));
        for (GSList* node = files; node != nullptr; node = node->next) {
          append_utf8_path(result, static_cast<const gchar*>(node->data));
        }
        g_slist_free_full(files, g_free);
      }
    }
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    fl_method_call_respond(req->method_call, response, nullptr);
    g_clear_object(&req->method_call);
  }
  if (req->app != nullptr && req->app->active_file_dialog == GTK_WIDGET(dialog)) {
    g_object_remove_weak_pointer(
        G_OBJECT(dialog),
        reinterpret_cast<gpointer*>(&req->app->active_file_dialog));
    req->app->active_file_dialog = nullptr;
  }
  gtk_widget_destroy(GTK_WIDGET(dialog));
}

static void on_drag_data_received(GtkWidget* widget,
                                  GdkDragContext* context,
                                  gint x,
                                  gint y,
                                  GtkSelectionData* selection_data,
                                  guint info,
                                  guint time,
                                  gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  notify_drag_state_changed(self, FALSE);
  gchar** uris = gtk_selection_data_get_uris(selection_data);
  if (uris != nullptr) {
    g_autoptr(FlValue) paths = fl_value_new_list();
    for (gint i = 0; uris[i] != nullptr; ++i) {
      gchar* path = g_filename_from_uri(uris[i], nullptr, nullptr);
      append_utf8_path(paths, path);
      g_free(path);
    }
    if (fl_value_get_length(paths) > 0 && self->drop_channel != nullptr) {
      fl_method_channel_invoke_method(self->drop_channel, "onFilesDropped",
                                      paths, nullptr, nullptr, nullptr);
    }
    g_strfreev(uris);
  }
}

static void file_picker_method_call_cb(FlMethodChannel* channel,
                                       FlMethodCall* method_call,
                                       gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  const gboolean is_pick_files = g_strcmp0(method, "pickFiles") == 0;
  const gboolean is_pick_directory = g_strcmp0(method, "pickDirectory") == 0;
  if (!is_pick_files && !is_pick_directory) {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }

  if (self->active_file_dialog != nullptr) {
    gtk_window_present(GTK_WINDOW(self->active_file_dialog));
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("BUSY", "File dialog is already open",
                                     nullptr));
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }

  FlValue* args = fl_method_call_get_args(method_call);
  const gchar* title = nullptr;
  gboolean allow_multiple = TRUE;
  if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* title_val = fl_value_lookup_string(args, "title");
    if (title_val != nullptr &&
        fl_value_get_type(title_val) == FL_VALUE_TYPE_STRING) {
      title = fl_value_get_string(title_val);
    }
    FlValue* multi_val = fl_value_lookup_string(args, "allowMultiple");
    if (multi_val != nullptr &&
        fl_value_get_type(multi_val) == FL_VALUE_TYPE_BOOL) {
      allow_multiple = fl_value_get_bool(multi_val);
    }
  }

  GtkWidget* dialog = gtk_file_chooser_dialog_new(
      title != nullptr && title[0] != '\0'
          ? title
          : (is_pick_directory ? "Add folder to context"
                               : "Attach image or file"),
      self->main_window,
      is_pick_directory ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER
                        : GTK_FILE_CHOOSER_ACTION_OPEN,
      "_Cancel", GTK_RESPONSE_CANCEL, "_Open", GTK_RESPONSE_ACCEPT, nullptr);
  if (!is_pick_directory) {
    gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(dialog),
                                         allow_multiple);
  }
  gtk_window_set_modal(GTK_WINDOW(dialog), TRUE);
  if (self->main_window != nullptr) {
    gtk_window_set_destroy_with_parent(GTK_WINDOW(dialog), TRUE);
  }

  FilePickerRequest* req = g_new0(FilePickerRequest, 1);
  req->app = self;
  g_object_add_weak_pointer(G_OBJECT(self),
                            reinterpret_cast<gpointer*>(&req->app));
  req->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  req->pick_directory = is_pick_directory;

  self->active_file_dialog = dialog;
  g_object_add_weak_pointer(
      G_OBJECT(dialog),
      reinterpret_cast<gpointer*>(&self->active_file_dialog));

  g_signal_connect_data(dialog, "response", G_CALLBACK(on_file_picker_response),
                        req, file_picker_request_free,
                        static_cast<GConnectFlags>(0));
  gtk_widget_show(dialog);
}

static gboolean is_tiling_desktop_env() {
  if (g_getenv("HYPRLAND_INSTANCE_SIGNATURE") != nullptr ||
      g_getenv("SWAYSOCK") != nullptr ||
      g_getenv("NIRI_SOCKET") != nullptr ||
      g_getenv("I3SOCK") != nullptr) {
    return TRUE;
  }
  const gchar* desktop = g_getenv("XDG_CURRENT_DESKTOP");
  if (desktop == nullptr) {
    desktop = g_getenv("XDG_SESSION_DESKTOP");
  }
  if (desktop == nullptr) {
    return FALSE;
  }
  g_autofree gchar* lower = g_ascii_strdown(desktop, -1);
  return strstr(lower, "hyprland") != nullptr ||
         strstr(lower, "sway") != nullptr ||
         strstr(lower, "niri") != nullptr ||
         strstr(lower, "river") != nullptr ||
         strstr(lower, "i3") != nullptr ||
         strstr(lower, "bspwm") != nullptr;
}

static void apply_linux_window_titlebar(GtkWindow* window,
                                        gboolean use_flutter_header) {
  if (window == nullptr) return;
  gtk_window_set_decorated(window, !use_flutter_header);
}

static void window_chrome_method_call_cb(FlMethodChannel* /*channel*/,
                                         FlMethodCall* method_call,
                                         gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "setTitleBarStyle") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    const gchar* style = (args != nullptr &&
                          fl_value_get_type(args) == FL_VALUE_TYPE_STRING)
                             ? fl_value_get_string(args)
                             : "auto";
    gboolean use_flutter = FALSE;
    if (g_strcmp0(style, "flutter") == 0) {
      use_flutter = TRUE;
    } else if (g_strcmp0(style, "native") == 0) {
      use_flutter = FALSE;
    } else {
      use_flutter = is_tiling_desktop_env();
    }
    apply_linux_window_titlebar(self->main_window, use_flutter);
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  fl_method_call_respond(method_call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  if (self->main_window != nullptr) {
    g_object_remove_weak_pointer(
        G_OBJECT(self->main_window),
        reinterpret_cast<gpointer*>(&self->main_window));
  }
  self->main_window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->main_window));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean tiling_wm = is_tiling_desktop_env();
  gboolean use_header_bar = !tiling_wm;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (tiling_wm) {
    gtk_window_set_decorated(window, FALSE);
    gtk_window_set_title(window, "Repultion");
  } else if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Repultion");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "Repultion");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  // Run Dart UI frames on a dedicated thread so high-refresh animations do
  // not stall while GTK presents the previous frame.
  fl_dart_project_set_ui_thread_policy(
      project, FL_UI_THREAD_POLICY_RUN_ON_SEPARATE_THREAD);
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

  clear_drop_handler(self);
  g_clear_object(&self->drop_channel);
  self->drop_channel = fl_method_channel_new(messenger, "agy_client/drop",
                                             FL_METHOD_CODEC(codec));
  self->view = GTK_WIDGET(view);
  g_object_add_weak_pointer(G_OBJECT(self->view),
                            reinterpret_cast<gpointer*>(&self->view));
  gtk_drag_dest_set(self->view, GTK_DEST_DEFAULT_ALL, nullptr, 0,
                    GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(self->view);
  self->drop_handler_id = g_signal_connect(
      self->view, "drag-data-received", G_CALLBACK(on_drag_data_received), self);
  self->drag_motion_handler_id = g_signal_connect(
      self->view, "drag-motion", G_CALLBACK(on_drag_motion), self);
  self->drag_leave_handler_id = g_signal_connect(
      self->view, "drag-leave", G_CALLBACK(on_drag_leave), self);

  if (self->file_picker_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->file_picker_channel,
                                              nullptr, nullptr, nullptr);
  }
  g_clear_object(&self->file_picker_channel);
  self->file_picker_channel = fl_method_channel_new(
      messenger, "agy_client/file_picker", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->file_picker_channel, file_picker_method_call_cb, self, nullptr);

  if (self->window_chrome_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->window_chrome_channel,
                                              nullptr, nullptr, nullptr);
  }
  g_clear_object(&self->window_chrome_channel);
  self->window_chrome_channel = fl_method_channel_new(
      messenger, "agy_client/window_chrome", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->window_chrome_channel, window_chrome_method_call_cb, self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  if (self->active_file_dialog != nullptr) {
    GtkWidget* dialog = self->active_file_dialog;
    g_object_remove_weak_pointer(
        G_OBJECT(dialog),
        reinterpret_cast<gpointer*>(&self->active_file_dialog));
    self->active_file_dialog = nullptr;
    gtk_widget_destroy(dialog);
  }
  clear_drop_handler(self);
  if (self->file_picker_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->file_picker_channel,
                                              nullptr, nullptr, nullptr);
  }
  if (self->window_chrome_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->window_chrome_channel,
                                              nullptr, nullptr, nullptr);
  }
  g_clear_object(&self->drop_channel);
  g_clear_object(&self->file_picker_channel);
  g_clear_object(&self->window_chrome_channel);
  if (self->main_window != nullptr) {
    g_object_remove_weak_pointer(
        G_OBJECT(self->main_window),
        reinterpret_cast<gpointer*>(&self->main_window));
    self->main_window = nullptr;
  }
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
