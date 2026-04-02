import 'package:macrepl/macrepl.dart';

abstract class User extends MacRepl {
  String get username;
  String? get email;
  int get id;
  bool? get isAdmin;
}

abstract class Post extends MacRepl {
  int get postId;
  String get title;
  String? get content;
  List<String>? get tags;
}

abstract class Hello extends MacRepl {
  String get name;
  List<String> get names;
  int? get identity;
}

// --- More complicated models for testing ---

abstract class Profile extends MacRepl {
  String get firstName;
  String get lastName;
  int? get age;
  List<String> get hobbies;
  Map<String, String>? get socialLinks; // nullable map
  User? get user; // nested nullable model
}

abstract class Comment extends MacRepl {
  int get commentId;
  String get message;
  DateTime? get createdAt;
  List<User>? get mentions;
  bool? get isPinned;
}

abstract class Blog extends MacRepl {
  int get blogId;
  String get title;
  List<Post> get posts; // nested list of models
  Map<String, int> get statistics; // non-nullable map
  bool get published;
  User? get author;
}

abstract class Chat extends MacRepl {
  String get chatId;
  List<User> get participants;
  Map<String, dynamic>? get metadata;
  List<Message>? get messages; // nested list
}

abstract class Message extends MacRepl {
  String get messageId;
  String get content;
  User get sender;
  DateTime get timestamp;
  List<String>? get attachments;
  bool? get isRead;
}
