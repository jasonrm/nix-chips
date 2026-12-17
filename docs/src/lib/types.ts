export interface ModuleOption {
  name: string;
  type: string;
  default?: string;
  defaultText?: string;
  description: string;
  example?: string;
  snippet?: string;
  required?: boolean;
  readOnly: boolean;
  declarations: string[];
}

export interface ModuleData {
  modulePath: string;
  category: string;
  name: string;
  options: ModuleOption[];
}

export interface IndexEntry {
  modulePath: string;
  category: string;
  name: string;
  optionCount: number;
  options: { name: string; type: string; description: string }[];
}
